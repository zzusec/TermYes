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
