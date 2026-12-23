import Foundation

@main
struct UpdateToolTests {
    @MainActor
    static func main() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("termyes-update-tool-tests-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let tool = root.appendingPathComponent("tool")
        let line = String(repeating: "diagnostic", count: 12)
        let body = """
        #!/bin/sh
        i=0
        while [ "$i" -lt 2000 ]; do
          printf '%s\\n' '\(line)'
          printf '%s\\n' '\(line)' >&2
          i=$((i+1))
        done
        printf '%s\\n' "$1"
        printf '%s\\n' 'failure detail' >&2
        exit 23
        """
        try body.write(to: tool, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let argument = "literal ; shell substitution $(false)"
        let started = Date()
        let result = await Task.detached(priority: .utility) {
            UpdateController.runTool(tool.path, [argument])
        }.value
        precondition(result.status == 23, "Nonzero tool exit status must remain visible")
        let expected = String(repeating: line + "\n", count: 2000)
        precondition(result.output == expected + argument + "\n", "Capture all stdout without interpreting arguments")
        precondition(result.error == expected + "failure detail", "Capture stderr separately, including output beyond a pipe buffer")
        precondition(Date().timeIntervalSince(started) < 10, "Large tool output must not deadlock")

        let success = await Task.detached {
            UpdateController.runTool("/bin/sh", ["-c", "printf 'ok'; printf '  warning\\n' >&2"])
        }.value
        precondition(success.status == 0 && success.output == "ok" && success.error == "warning")
        let missing = await Task.detached {
            UpdateController.runTool(root.appendingPathComponent("missing").path, [])
        }.value
        precondition(missing.status == 127 && !missing.error.isEmpty, "Launch failures must be visible")

        let pidFile = root.appendingPathComponent("child-pid")
        let hanging = root.appendingPathComponent("hanging-tool")
        let hangScript = """
        #!/usr/bin/python3
        import os, pathlib, signal, subprocess, sys, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        child = subprocess.Popen([sys.executable, "-c", "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)"])
        pathlib.Path(\( String(reflecting: pidFile.path) )).write_text(f"{os.getpid()} {child.pid}")
        time.sleep(30)
        """
        try hangScript.write(to: hanging, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hanging.path)
        let hangStart = Date()
        let timedOut = await Task.detached {
            UpdateController.runTool(hanging.path, [], timeout: 0.3)
        }.value
        precondition(timedOut.status == 127 && timedOut.error.contains("timed out"),
                     "R-02: Hanging update tool must time out visibly: \(timedOut)")
        precondition(Date().timeIntervalSince(hangStart) < 5, "R-02: Tool timeout must bound total wait")
        let pids = try String(contentsOf: pidFile, encoding: .utf8).split(separator: " ").compactMap { Int32($0) }
        precondition(pids.count == 2)
        for pid in pids {
            var exited = false
            for _ in 0..<50 {
                if kill(pid, 0) != 0 && errno == ESRCH { exited = true; break }
                usleep(20_000)
            }
            precondition(exited, "R-02: Process group member \(pid) must be terminated on timeout")
        }

        let signed = URL(fileURLWithPath: "/usr/bin/true")
        let other = URL(fileURLWithPath: "/usr/bin/false")
        let adHoc = root.appendingPathComponent("ad-hoc")
        try files.copyItem(at: signed, to: adHoc)
        let sign = UpdateController.runTool("/usr/bin/codesign", ["--force", "--sign", "-", adHoc.path])
        precondition(sign.status == 0, sign.error)
        try UpdateController.checkSigningIdentity(installed: adHoc, staged: signed)
        try UpdateController.checkSigningIdentity(installed: signed, staged: signed)
        for candidate in [other, adHoc] {
            do {
                try UpdateController.checkSigningIdentity(installed: signed, staged: candidate)
                preconditionFailure("A signed installation must reject a changed identity")
            } catch {
                precondition(error.localizedDescription.contains("签名身份不匹配"))
            }
        }
        print("Update tool tests passed: output capture, launch failures, signing identity and ad-hoc migration.")
    }
}
