import Darwin
import Foundation

@main
struct TermYesUpdateInstaller {
    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count == 6,
              let parentPID = Int32(arguments[1]) else { exit(64) }

        let staged = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let installed = URL(fileURLWithPath: arguments[3], isDirectory: true)
        let backup = URL(fileURLWithPath: arguments[4], isDirectory: true)
        let logURL = URL(fileURLWithPath: arguments[5])
        var logLines: [String] = []
        let skipLaunch = ProcessInfo.processInfo.environment["TERMOSAIC_UPDATE_SKIP_LAUNCH"] == "1"
        var backedUp = false

        func log(_ message: String) {
            logLines.append("\(ISO8601DateFormatter().string(from: Date())) \(message)")
            try? logLines.joined(separator: "\n").appending("\n").write(to: logURL, atomically: true, encoding: .utf8)
        }

        for _ in 0..<300 where kill(parentPID, 0) == 0 { usleep(100_000) }
        if kill(parentPID, 0) == 0 {
            log("Timed out waiting for TermYes to exit")
            exit(1)
        }

        let fileManager = FileManager.default
        do {
            guard !fileManager.fileExists(atPath: backup.path) else {
                throw InstallerError.backupExists
            }
            guard fileManager.fileExists(atPath: staged.path), fileManager.fileExists(atPath: installed.path) else {
                throw InstallerError.missingApplication
            }

            try fileManager.moveItem(at: installed, to: backup)
            backedUp = true
            log("Backed up existing application")

            let copy = run("/usr/bin/ditto", [staged.path, installed.path])
            guard copy == 0 else { throw InstallerError.copyFailed(copy) }

            let verify = run("/usr/bin/codesign", ["--verify", "--deep", "--strict", installed.path])
            guard verify == 0 else { throw InstallerError.signatureFailed(verify) }

            if !skipLaunch {
                let openStatus = run("/usr/bin/open", [installed.path])
                guard openStatus == 0 else { throw InstallerError.launchFailed(openStatus) }
            }
        } catch {
            log("Update failed: \(error.localizedDescription)")
            var canRelaunch = !backedUp && fileManager.fileExists(atPath: installed.path)
            if backedUp {
                do {
                    if fileManager.fileExists(atPath: installed.path) { try fileManager.removeItem(at: installed) }
                    try fileManager.moveItem(at: backup, to: installed)
                    log("Restored existing application")
                    canRelaunch = true
                } catch {
                    log("Rollback failed: \(error.localizedDescription); backup retained at \(backup.path)")
                }
            }
            // The controller already exited, even if a precondition or the first move failed.
            if canRelaunch && !skipLaunch {
                let status = run("/usr/bin/open", [installed.path])
                if status == 0 { log("Relaunched existing application") }
                else { log("Existing application launch failed with status \(status)") }
            }
            exit(1)
        }

        // The new app is verified and may already be running. Cleanup can partially
        // delete a backup, so a cleanup error must never enter the rollback path.
        var cleanupFailed = false
        for path in [backup, staged] {
            do {
                try fileManager.removeItem(at: path)
            } catch {
                cleanupFailed = true
                log("Update failed: installed application retained; cleanup failed at \(path.path): \(error.localizedDescription)")
            }
        }
        if cleanupFailed { exit(1) }
        log(skipLaunch ? "Update installed (launch skipped)" : "Update installed and application relaunched")
        exit(0)
    }

    private static func run(_ path: String, _ arguments: [String], timeout: TimeInterval? = nil) -> Int32 {
        let effectiveTimeout = timeout ?? (
            ProcessInfo.processInfo.environment["TERMOSAIC_INSTALLER_TOOL_TIMEOUT"]
                .flatMap(TimeInterval.init) ?? 120
        )
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return 127 }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
            return 127
        }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return 127 }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else {
            return 127
        }
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        guard !argv.dropLast().contains(nil) else { return 127 }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attributes, argv, environ) == 0,
              pid > 1, pid != getpgrp() else {
            return 127
        }
        var deadline = DispatchTime.now() + effectiveTimeout
        var sentSignal: Int32 = 0
        var status: Int32 = 0
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                if sentSignal != 0 {
                    _ = kill(-pid, SIGKILL)
                    return 124
                }
                let low = status & 0x7f
                return low == 0 ? ((status >> 8) & 0xff) : (128 + low)
            }
            if waited < 0 && errno != EINTR {
                return 127
            }
            if DispatchTime.now() >= deadline {
                if sentSignal == SIGKILL {
                    return 124
                }
                sentSignal = sentSignal == 0 ? SIGTERM : SIGKILL
                _ = kill(-pid, sentSignal)
                deadline = .now() + (sentSignal == SIGTERM ? 0.5 : 1.0)
            }
            usleep(20_000)
        }
    }

    private enum InstallerError: LocalizedError {
        case missingApplication, backupExists, copyFailed(Int32), signatureFailed(Int32), launchFailed(Int32)
        var errorDescription: String? {
            switch self {
            case .backupExists: return "A previous update backup exists; recover or remove it before retrying"
            case .missingApplication: return "Staged or installed application is missing"
            case .copyFailed(let code): return "ditto failed with status \(code)"
            case .signatureFailed(let code): return "codesign verification failed with status \(code)"
            case .launchFailed(let code): return "open failed with status \(code)"
            }
        }
    }
}
