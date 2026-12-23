import Darwin
import Foundation

/// Synchronous runner for the updater's short-lived system tools, not the installer itself.
enum UpdateTool {
    struct Failure: LocalizedError {
        let tool: String
        let timedOut: Bool
        let stopped: Bool

        var errorDescription: String? {
            let reason = timedOut ? "timed out" : "could not be monitored"
            return "\(tool) \(reason)" + (stopped ? "" : "; could not confirm process group exit")
        }
    }

    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval,
                    stdout: URL? = nil, stderr: URL? = nil) throws -> Int32 {
        func check(_ code: Int32) throws {
            if code != 0 { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }

        // Create a private session and process group atomically, before the tool can fork.
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, stdout?.path ?? "/dev/null", O_WRONLY, 0))
        try check(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, stderr?.path ?? "/dev/null", O_WRONLY, 0))
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        guard !argv.dropLast().contains(nil) else { throw POSIXError(.ENOMEM) }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, path, &actions, &attributes, argv, environ))

        let tool = URL(fileURLWithPath: path).lastPathComponent
        guard pid > 1, pid != getpgrp() else { throw Failure(tool: tool, timedOut: false, stopped: false) }
        defer { reap(pid) }
        var deadline = DispatchTime.now() + timeout
        var signal: Int32 = 0
        var members = [pid_t](repeating: 0, count: 2)
        while true {
            // Keep the leader waitable until the last signal: its PID/PGID cannot be reused.
            // On Darwin the unreaped leader is itself listed, even after it exits.
            var info = siginfo_t()
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
                if errno == EINTR && DispatchTime.now() < deadline { continue }
                throw Failure(tool: tool, timedOut: signal != 0, stopped: false)
            }
            if info.si_pid == pid,
               proc_listpgrppids(pid, &members, Int32(2 * MemoryLayout<pid_t>.stride)) == 1,
               members[0] == pid {
                guard signal == 0 else { throw Failure(tool: tool, timedOut: true, stopped: true) }
                return info.si_code == Int32(CLD_EXITED) ? info.si_status : (128 + info.si_status)
            }
            if DispatchTime.now() >= deadline {
                guard signal != SIGKILL else { throw Failure(tool: tool, timedOut: true, stopped: false) }
                signal = signal == 0 ? SIGTERM : SIGKILL
                _ = kill(-pid, signal)
                deadline = .now() + (signal == SIGTERM ? 0.5 : 1)
            }
            usleep(20_000)
        }
    }

    private static func reap(_ pid: pid_t) {
        guard waitpid(pid, nil, WNOHANG) == 0 else { return }
        // An uninterruptible child must not stall rollback or leave a zombie when it exits later.
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler {
            _ = waitpid(pid, nil, WNOHANG)
            source.cancel()
        }
        source.activate()
    }
}
