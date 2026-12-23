import AppKit
import Combine
import Darwin

@MainActor
final class ScheduledContinueController: NSObject, ObservableObject {
    static let shared = ScheduledContinueController()

    @Published private(set) var windowStartMinutes: Int?
    @Published private(set) var windowAgents: Set<ContinueAgent>
    @Published private(set) var nextContinueDate: Date?
    @Published private(set) var lastContinueStatus: String?
    @Published private(set) var lastContinueDetail: String?
    @Published private(set) var lastContinueReport: String?

    nonisolated private static let savedResultRetention: TimeInterval = 7 * 24 * 60 * 60

    private var windowTimer: Timer?
    private var windowAnchor: Date?
    private(set) var continuing = false
    private var started = false
    private var scheduleRevision = 0
    private let defaults: UserDefaults
    private let home: String
    private let managerPath: String?
    private let openAgentWindows: @MainActor ([ContinueAgent], String, String) -> [String]
    private let closeAgentWindow: @MainActor (ContinueAgent) -> Void
    private let closeAgentWindows: @MainActor () -> Void

    init(
        defaults: UserDefaults = .standard,
        home: String = NSHomeDirectory(),
        manager: String? = Bundle.main.url(forResource: "manage", withExtension: "py", subdirectory: "AgentGuard")?.path,
        openAgentWindows: @escaping @MainActor ([ContinueAgent], String, String) -> [String] = {
            TerminalManager.shared.openAgentContinueWindows($0, scriptPath: $1, resultDirectory: $2)
        },
        closeAgentWindow: @escaping @MainActor (ContinueAgent) -> Void = {
            TerminalManager.shared.closeAgentContinueWindow($0)
        },
        closeAgentWindows: @escaping @MainActor () -> Void = {
            TerminalManager.shared.closeAgentContinueWindows()
        }
    ) {
        self.defaults = defaults
        self.home = home
        managerPath = manager
        self.openAgentWindows = openAgentWindows
        self.closeAgentWindow = closeAgentWindow
        self.closeAgentWindows = closeAgentWindows
        let savedMinutes = defaults.object(forKey: "autoContinueWindowStartMinutes") as? Int
        windowStartMinutes = savedMinutes.flatMap { (0..<1440).contains($0) ? $0 : nil }
        windowAgents = Set(ContinueSchedule.selectedAgents(
            from: defaults.stringArray(forKey: "autoContinueWindowAgents")
        ))
        windowAnchor = defaults.object(forKey: "autoContinueWindowAnchorDate") as? Date
        super.init()
        lastContinueReport = Self.loadSavedReport(home: home)
    }

    func start() {
        guard !started else { return }
        started = true
        scheduleWindow()
    }

    func setWindowSchedule(minutes: Int?, agents: Set<ContinueAgent>) {
        if let minutes, !(0..<1440).contains(minutes) { return }
        if minutes != nil && agents.isEmpty { return }
        scheduleRevision += 1
        windowAgents = agents
        defaults.set(agents.map(\.rawValue).sorted(), forKey: "autoContinueWindowAgents")
        windowStartMinutes = minutes
        lastContinueStatus = nil
        lastContinueDetail = nil
        if let minutes {
            defaults.set(minutes, forKey: "autoContinueWindowStartMinutes")
            // Confirming the picker is an explicit new schedule, even when the
            // selected HH:mm and agents match yesterday's saved values.
            windowAnchor = ContinueSchedule.firstAnchor(minutes: minutes, after: Date())
            defaults.set(windowAnchor, forKey: "autoContinueWindowAnchorDate")
        } else {
            defaults.set(-1, forKey: "autoContinueWindowStartMinutes")
            defaults.removeObject(forKey: "autoContinueWindowAnchorDate")
            windowAnchor = nil
        }
        scheduleWindow()
    }

    var windowScheduleDescription: String {
        guard let windowStartMinutes else { return "关闭" }
        return String(format: "%02d:%02d", windowStartMinutes / 60, windowStartMinutes % 60)
    }

    var nextContinueDescription: String {
        guard let nextContinueDate else { return "未启用" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = .current
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm z"
        return formatter.string(from: nextContinueDate)
    }

    /// Today's anchor date, used to seed the time picker.
    var windowStartDate: Date? {
        guard let windowStartMinutes else { return nil }
        var components = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        components.hour = windowStartMinutes / 60
        components.minute = windowStartMinutes % 60
        components.second = 0
        return Calendar.current.date(from: components)
    }

    /// Resumes each selected agent's most recent conversation at every five-hour boundary.
    private func scheduleWindow() {
        windowTimer?.invalidate()
        windowTimer = nil
        nextContinueDate = nil
        guard let windowStartMinutes, !windowAgents.isEmpty else { return }
        if windowAnchor == nil {
            windowAnchor = ContinueSchedule.firstAnchor(minutes: windowStartMinutes, after: Date())
            defaults.set(windowAnchor, forKey: "autoContinueWindowAnchorDate")
        }
        guard let windowAnchor else { return }
        let fireDate = ContinueSchedule.nextFire(after: Date(), anchor: windowAnchor)
        nextContinueDate = fireDate

        let timer = Timer(fireAt: fireDate, interval: 0, target: self, selector: #selector(windowOpened), userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        windowTimer = timer
    }

    func continueNow() {
        continueSelectedAgents()
    }

    @objc private func windowOpened() {
        scheduleWindow()
        continueSelectedAgents()
    }

    private func continueSelectedAgents() {
        let selectedAgents = ContinueSchedule.selectedAgents(
            from: windowAgents.map(\.rawValue)
        )
        guard !continuing, !selectedAgents.isEmpty else { return }
        continuing = true
        lastContinueStatus = "正在发送继续…"
        lastContinueDetail = nil
        let revision = scheduleRevision
        let home = home
        let manager = managerPath
        let resultDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("termyes-window-continue-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        do {
            try FileManager.default.createDirectory(at: resultDirectory, withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
        } catch {
            continuing = false
            lastContinueStatus = "继续发送失败"
            lastContinueDetail = "无法创建继续任务结果目录：\(error.localizedDescription)"
            return
        }
        Task {
            defer {
                continuing = false
                try? FileManager.default.removeItem(at: resultDirectory)
                // Every path — success, failure, timeout, or cancellation — retires the
                // dedicated windows this continue round opened. User windows are never touched.
                closeAgentWindows()
            }
            let checks = await Task.detached(priority: .utility) {
                selectedAgents.map { agent in
                    (agent, Self.ensureReady(agent, home: home, manager: manager))
                }
            }.value
            guard revision == scheduleRevision else { return }
            let ready = checks.compactMap { $0.1 == nil ? $0.0 : nil }
            let continueScript = manager.map {
                URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("continue_task.py").path
            }
            let windowFailures = continueScript.map {
                ready.isEmpty ? [] : openAgentWindows(ready, $0, resultDirectory.path)
            } ?? []
            let launched = ready.filter { agent in
                !windowFailures.contains { $0.hasPrefix(agent.rawValue + "：") }
            }
            let results = await withTaskGroup(of: (ContinueAgent, String?, String).self) { group in
                for agent in launched {
                    group.addTask {
                        let outcome = Self.awaitWindowContinueOutcome(agent, resultDirectory: resultDirectory.path, home: home)
                        await self.closeAgentWindow(agent)
                        return (agent, outcome.failure, outcome.reportSection)
                    }
                }
                var results: [(ContinueAgent, String?, String)] = []
                for await result in group { results.append(result) }
                return results.sorted { $0.0.rawValue < $1.0.rawValue }
            }
            guard revision == scheduleRevision else { return }
            let failures = checks.compactMap { check -> String? in
                check.1.map { "\(check.0.rawValue)：\($0)" }
            } + results.compactMap { result -> String? in
                result.1.map { "\(result.0.rawValue)：\($0)" }
            } + windowFailures
            lastContinueDetail = failures.isEmpty ? nil : failures.joined(separator: "；")
            let successCount = results.filter { $0.1 == nil }.count
            lastContinueStatus = failures.isEmpty
                ? "继续请求成功（\(successCount)/\(selectedAgents.count)）"
                : "继续请求 \(successCount)/\(selectedAgents.count)，\(failures.count) 项失败"
            var reportSections = results.map(\.2).filter { !$0.isEmpty }
            for check in checks {
                if let err = check.1 {
                    reportSections.append("[\(check.0.rawValue)] 前置检查失败：\(err)")
                }
            }
            for winFail in windowFailures {
                reportSections.append("[窗口] \(winFail)")
            }
            if !reportSections.isEmpty {
                lastContinueReport = reportSections.joined(separator: "\n\n────────\n\n")
            } else if let persisted = Self.loadSavedReport(home: home) {
                lastContinueReport = persisted
            }
        }
    }

    nonisolated static func ensureReady(_ agent: ContinueAgent, home: String, manager: String?) -> String? {
        guard agent.executablePath(home: home) != nil else { return "未找到命令" }
        guard let manager else { return "缺少守卫管理器" }
        let result = run("/usr/bin/python3", ["-B", manager, "ensure", agent.rawValue], home: home)
        return result.code == 0 ? nil : "守卫检查失败（\(result.code)）：\(result.detail ?? "无错误输出")"
    }

    private struct ContinueResult: Codable {
        let code: Int
        let hasReply: Bool
        let detail: String?
        let reply: String?
        let errorOutput: String?
        let cwd: String?
        let sessionId: String?
        let recordedAt: String?
    }

    func clearSavedContinueResults() {
        let directory = Self.savedResultsDirectory(home: home)
        if let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "json" {
                try? FileManager.default.removeItem(at: item)
            }
        }
        lastContinueReport = nil
    }

    func refreshSavedContinueResults() {
        lastContinueReport = Self.loadSavedReport(home: home)
    }

    nonisolated private static func savedResultsDirectory(home: String) -> URL {
        URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/Termosaic/ContinueResults", isDirectory: true)
    }

    nonisolated private static func formatResultSection(_ agent: ContinueAgent, _ result: ContinueResult) -> String {
        var header = "[\(agent.rawValue)] 状态：" + (result.code == 0 && result.hasReply ? "成功" : "失败（退出码 \(result.code)）")
        if let stamp = result.recordedAt, !stamp.isEmpty {
            header += " · \(stamp)"
        }
        if let session = result.sessionId, !session.isEmpty {
            header += "\n会话 ID：\(session)"
        }
        if let cwd = result.cwd, !cwd.isEmpty {
            header += "\n工作目录：\(cwd)"
        }
        if let detail = result.detail, !detail.isEmpty {
            header += "\n诊断信息：\(detail)"
        }
        if let reply = result.reply, !reply.isEmpty {
            header += "\n\n回复内容：\n\(reply)"
        }
        if let errorOut = result.errorOutput, !errorOut.isEmpty, errorOut != result.detail {
            header += "\n\n标准错误：\n\(errorOut)"
        }
        return header
    }

    nonisolated private static func persistSavedResult(_ agent: ContinueAgent, _ result: ContinueResult, home: String) {
        let fm = FileManager.default
        let dir = savedResultsDirectory(home: home)
        do {
            var isSymlink = false
            if let values = try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                isSymlink = true
            }
            guard !isSymlink else { return }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            pruneSavedResults(in: dir)
            let target = dir.appendingPathComponent(agent.rawValue + ".json")
            if !fm.fileExists(atPath: target.path) {
                let temp = dir.appendingPathComponent(".\(agent.rawValue).\(UUID().uuidString).tmp")
                let encoded = try JSONEncoder().encode(result)
                guard fm.createFile(atPath: temp.path, contents: encoded, attributes: [.posixPermissions: 0o600]) else { return }
                _ = try? fm.replaceItemAt(target, withItemAt: temp)
                try? fm.removeItem(at: temp)
            }
        } catch {
            // Best-effort mirror when continue_task.py did not already write the saved file.
        }
    }

    nonisolated private static func pruneSavedResults(in directory: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-savedResultRetention)
        for item in items where item.pathExtension == "json" {
            if let attrs = try? fm.attributesOfItem(atPath: item.path),
               let mtime = attrs[.modificationDate] as? Date,
               mtime < cutoff {
                try? fm.removeItem(at: item)
            }
        }
    }

    nonisolated static func loadSavedReport(home: String) -> String? {
        let fm = FileManager.default
        let dir = savedResultsDirectory(home: home)
        guard fm.fileExists(atPath: dir.path) else { return nil }
        pruneSavedResults(in: dir)
        var sections: [String] = []
        for agent in ContinueAgent.allCases {
            let file = dir.appendingPathComponent(agent.rawValue + ".json")
            guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular,
                  let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue,
                  (mode & 0o777) == 0o600,
                  let data = try? Data(contentsOf: file),
                  let decoded = try? JSONDecoder().decode(ContinueResult.self, from: data) else {
                continue
            }
            sections.append(formatResultSection(agent, decoded))
        }
        return sections.isEmpty ? nil : sections.joined(separator: "\n\n────────\n\n")
    }

    nonisolated private static func awaitWindowContinueOutcome(
        _ agent: ContinueAgent,
        resultDirectory: String,
        home: String,
        timeout: TimeInterval = 165
    ) -> (failure: String?, reportSection: String) {
        let path = URL(fileURLWithPath: resultDirectory).appendingPathComponent(agent.rawValue + ".json")
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if FileManager.default.fileExists(atPath: path.path) {
                do {
                    let result = try JSONDecoder().decode(ContinueResult.self, from: Data(contentsOf: path))
                    persistSavedResult(agent, result, home: home)
                    let section = formatResultSection(agent, result)
                    if result.code != 0 {
                        return ("模型请求失败（\(result.code)）：\(result.detail ?? "无错误输出")", section)
                    }
                    let failure = result.hasReply ? nil : (result.detail ?? "模型未返回内容")
                    return (failure, section)
                } catch {
                    let msg = "无法读取窗口继续结果：\(error.localizedDescription)"
                    return (msg, "[\(agent.rawValue)] \(msg)")
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        let timeoutMsg = "窗口继续超时，未取得模型回复"
        return (timeoutMsg, "[\(agent.rawValue)] \(timeoutMsg)")
    }

    nonisolated static func awaitWindowContinue(_ agent: ContinueAgent, resultDirectory: String, timeout: TimeInterval = 165) -> String? {
        let path = URL(fileURLWithPath: resultDirectory).appendingPathComponent(agent.rawValue + ".json")
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if FileManager.default.fileExists(atPath: path.path) {
                do {
                    let result = try JSONDecoder().decode(ContinueResult.self, from: Data(contentsOf: path))
                    if result.code != 0 { return "模型请求失败（\(result.code)）：\(result.detail ?? "无错误输出")" }
                    return result.hasReply ? nil : result.detail ?? "模型未返回内容"
                } catch {
                    return "无法读取窗口继续结果：\(error.localizedDescription)"
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        return "窗口继续超时，未取得模型回复"
    }

    nonisolated static func run(_ path: String, _ arguments: [String], home: String, timeout: TimeInterval = 120) -> (code: Int32, hasReply: Bool, detail: String?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: home)
        process.environment = ProcessInfo.processInfo.environment.merging([
            "HOME": home,
            "PATH": "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        ]) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("termyes-continue-\(UUID().uuidString)")
        let errorURL = outputURL.appendingPathExtension("stderr")
        var output: FileHandle?
        var errors: FileHandle?
        defer {
            output?.closeFile()
            errors?.closeFile()
            try? FileManager.default.removeItem(at: outputURL)
            try? FileManager.default.removeItem(at: errorURL)
        }
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              FileManager.default.createFile(atPath: errorURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let outputHandle = try? FileHandle(forWritingTo: outputURL),
              let errorHandle = try? FileHandle(forWritingTo: errorURL) else {
            return (-1, false, "无法创建请求输出文件")
        }
        output = outputHandle
        errors = errorHandle
        process.standardOutput = outputHandle
        process.standardError = errorHandle
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
            let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
            if timedOut {
                process.terminate()
                if finished.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            process.waitUntilExit()
            outputHandle.synchronizeFile()
            errorHandle.synchronizeFile()
            let reply = readOutput(outputURL)
            let error = readOutput(errorURL)
            let hasReply = !reply.isEmpty
            let detail = timedOut ? "执行超时（\(timeout) 秒）" :
                (error.isEmpty ? (reply.isEmpty ? nil : String(reply.prefix(2000))) : String(error.prefix(2000)))
            return (timedOut ? -1 : process.terminationStatus, hasReply, detail)
        } catch {
            return (-1, false, error.localizedDescription)
        }
    }

    nonisolated private static func readOutput(_ url: URL) -> String {
        guard let reader = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { reader.closeFile() }
        return String(decoding: reader.readData(ofLength: 8192), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
