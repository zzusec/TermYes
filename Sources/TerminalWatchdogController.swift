import AppKit
import Combine
import Foundation

struct TerminalWindowSummary: Equatable, Identifiable {
    let windowID: Int
    let badgeNumber: Int
    let badgeLabel: String
    let windowName: String
    let isBusy: Bool
    let processes: [String]

    var id: Int { windowID }

    var activeProcessName: String? {
        TerminalHealthAnalyzer.activeProcessName(from: processes)
    }

    var shortProcessOrShellLabel: String {
        if let active = activeProcessName {
            return active
        }
        if let lastShell = processes.last.map(TerminalHealthAnalyzer.normalizedProcessToken),
           !lastShell.isEmpty {
            return "\(lastShell)（空闲）"
        }
        return isBusy ? "运行中" : "空闲终端"
    }

    var menuTitle: String {
        "\(badgeLabel) \(shortProcessOrShellLabel)"
    }
}

struct TerminalTabObservation: Equatable {
    let windowID: Int
    let windowName: String
    let isBusy: Bool
    let processes: [String]
    let contents: String
}

enum TerminalRecoveryCommand: String, Equatable {
    case retry = "重试"
    case continueWork = "继续"
}

enum TerminalHealthVerdict: Equatable {
    case idleShell
    case activeProgress
    case draftInInput
    case quietWaiting(stalledSeconds: TimeInterval)
    case errorStopped(reason: String)
    case stalledTimeout(stalledSeconds: TimeInterval)
}

enum TerminalHealthAnalyzer {
    static let checkInterval: TimeInterval = 4 * 60
    static let stallTimeout: TimeInterval = 20 * 60
    static let stallEvaluationTolerance: TimeInterval = 5
    static let stillnessConfirmDelay: TimeInterval = 1.5
    static let submitEnterDelay: TimeInterval = 0.25

    private static let idleShellNames: Set<String> = [
        "login", "zsh", "-zsh", "bash", "-bash", "sh", "-sh",
        "fish", "-fish", "tcsh", "-tcsh", "csh", "-csh", "ksh", "-ksh"
    ]

    private static let spinnerCharacters = CharacterSet(charactersIn: "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏◐◓◑◒✳✻✽✢↻⟳")

    private static let placeholderInputPrefixes: [String] = [
        "ask codex",
        "try \"",
        "try “",
        "type a message",
        "type your message",
        "enter a prompt",
        "send a message",
        "ask anything",
        "输入消息",
        "输入指令"
    ]

    private static let directErrorLinePrefixes: [String] = [
        "■ ",
        "✗ ",
        "✖ ",
        "❌ ",
        "error:",
        "api error:",
        "apierror:",
        "openai error:",
        "anthropic error:",
        "gemini error:",
        "network error:",
        "stream error:",
        "connection error:",
        "fatal:",
        "panic:",
        "traceback (most recent call last):",
        "└ connection failed",
        "└ error",
        "└ stream disconnected",
        "caused by:"
    ]

    private static let highConfidenceErrorPhrases: [String] = [
        "stream disconnected",
        "idle timeout waiting for sse",
        "waiting for sse",
        "sse error",
        "stream ended unexpectedly",
        "incomplete chunked",
        "premature close",
        "prematurely closed",
        "error sending request",
        "connection failed:",
        "connection reset by peer",
        "connection reset",
        "connection closed",
        "connection refused",
        "connection aborted",
        "connection lost",
        "socket hang up",
        "peer closed connection",
        "broken pipe",
        "unexpected eof",
        "econnreset",
        "etimedout",
        "econnrefused",
        "ehostunreach",
        "enetunreach",
        "epipe",
        "enotfound",
        "request timed out",
        "gateway timeout",
        "upstream timeout",
        "upstream request timeout",
        "idle timeout",
        "deadline exceeded",
        "operation timed out",
        "500 internal server error",
        "502 bad gateway",
        "503 service unavailable",
        "504 gateway timeout",
        "529 overloaded",
        "unexpected status 50",
        "unexpected status 52",
        "unexpected status 429",
        "http 500",
        "http 502",
        "http 503",
        "http 504",
        "http 429",
        "status code: 50",
        "status code 50",
        "status code: 429",
        "overloaded_error",
        "rate_limit_error",
        "rate limit exceeded",
        "too many requests",
        "server_error",
        "exceeded retry limit",
        "max retries exceeded",
        "流式传输中断",
        "流已断开",
        "连接中断",
        "网络连接失败",
        "网络异常",
        "连接超时",
        "请求超时",
        "响应超时",
        "服务器繁忙",
        "服务不可用"
    ]

    static func normalizedProcessToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lastComponent = (trimmed as NSString).lastPathComponent
        if lastComponent.hasPrefix("-") {
            return String(lastComponent.dropFirst())
        }
        return lastComponent
    }

    static func activeProcessName(from processes: [String]) -> String? {
        for raw in processes.reversed() {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let base = (trimmed as NSString).lastPathComponent
            let lower = base.lowercased()
            if idleShellNames.contains(lower) {
                continue
            }
            let stripped = base.hasPrefix("-") ? String(base.dropFirst()) : base
            if idleShellNames.contains(stripped.lowercased()) || stripped.isEmpty {
                continue
            }
            return stripped
        }
        return nil
    }

    static func isIdleShell(_ observation: TerminalTabObservation) -> Bool {
        !observation.isBusy && activeProcessName(from: observation.processes) == nil
    }

    /// Normalizes pure UI timers and spinner glyphs so a stuck spinner running for 20+ minutes
    /// without producing any new output is detected as stalled rather than mistaken for progress.
    static func normalizedProgressText(from rawContents: String) -> String {
        guard !rawContents.isEmpty else { return "" }
        var lines: [String] = []
        for rawLine in rawContents.components(separatedBy: .newlines) {
            var line = stripANSIEscapes(rawLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            line = String(line.unicodeScalars.map { spinnerCharacters.contains($0) ? "*" : Character($0) })
            line = replaceRegex(
                in: line,
                pattern: "\\([0-9hms\\s]+([•·]\\s*(?:esc|ctrl\\+c) to interrupt)\\)",
                template: "(<timer> $1)"
            )
            line = replaceRegex(
                in: line,
                pattern: "((?:Working|Thinking|Reconnecting|Running)[^()\\n]{0,40})\\([0-9hms\\s]+\\)",
                template: "$1(<timer>)"
            )
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    static func hasUncommittedUserDraft(in rawContents: String) -> Bool {
        let nonEmpty = cleanedNonEmptyLines(from: rawContents)
        let withoutChrome = stripFooterChrome(from: nonEmpty, preserveDraftPrompt: true)
        guard let lastLine = withoutChrome.last else { return false }
        guard let promptBody = extractPromptText(from: lastLine) else { return false }
        if promptBody.isEmpty || isPlaceholderPrompt(promptBody) {
            return false
        }
        if promptBody == TerminalRecoveryCommand.retry.rawValue
            || promptBody == TerminalRecoveryCommand.continueWork.rawValue {
            return false
        }
        return true
    }

    static func detectStoppedErrorReason(in rawContents: String) -> String? {
        let nonEmpty = cleanedNonEmptyLines(from: rawContents)
        guard !nonEmpty.isEmpty else { return nil }
        let bodyLines = stripFooterChrome(from: nonEmpty, preserveDraftPrompt: false)
        guard !bodyLines.isEmpty else { return nil }

        // Isolate only the output produced after the most recent submitted user prompt so an
        // already-recovered historical error higher on screen never re-triggers retries.
        let turnOutputLines: ArraySlice<String>
        if let lastPromptIndex = bodyLines.lastIndex(where: { line in
            guard let prompt = extractPromptText(from: line) else { return false }
            return !prompt.isEmpty && !isPlaceholderPrompt(prompt)
        }) {
            let nextIndex = bodyLines.index(after: lastPromptIndex)
            guard nextIndex < bodyLines.endIndex else { return nil }
            turnOutputLines = bodyLines[nextIndex..<bodyLines.endIndex]
        } else {
            turnOutputLines = bodyLines.suffix(8)
        }

        let tailCandidates = turnOutputLines.suffix(6)
        for line in tailCandidates.reversed() {
            if isLikelyCodeOrDiffLine(line) {
                continue
            }
            if matchesErrorLine(line) {
                return summarizeErrorLine(line)
            }
        }
        return nil
    }

    static func evaluate(
        initial: TerminalTabObservation,
        confirmed: TerminalTabObservation?,
        now: Date,
        lastProgressAt: Date,
        lastProgressDigest: String?
    ) -> TerminalHealthVerdict {
        let latest = confirmed ?? initial
        if isIdleShell(latest) {
            return .idleShell
        }

        let normalized = normalizedProgressText(from: latest.contents)
        let stalledSeconds = max(0, now.timeIntervalSince(lastProgressAt))
        let reachedStallTimeout = stalledSeconds >= (stallTimeout - stallEvaluationTolerance)

        // If the raw screen text changed during the 1.5s confirmation window, the process is
        // actively streaming output or counting through its built-in automatic reconnect loop.
        if let confirmed, confirmed.contents != initial.contents {
            if let lastProgressDigest, normalized == lastProgressDigest {
                if reachedStallTimeout {
                    return hasUncommittedUserDraft(in: latest.contents)
                        ? .draftInInput
                        : .stalledTimeout(stalledSeconds: stalledSeconds)
                }
                return .quietWaiting(stalledSeconds: stalledSeconds)
            }
            return .activeProgress
        }

        if let reason = detectStoppedErrorReason(in: latest.contents) {
            if hasUncommittedUserDraft(in: latest.contents) {
                return .draftInInput
            }
            return .errorStopped(reason: reason)
        }

        if let lastProgressDigest, normalized == lastProgressDigest {
            if reachedStallTimeout {
                if hasUncommittedUserDraft(in: latest.contents) {
                    return .draftInInput
                }
                return .stalledTimeout(stalledSeconds: stalledSeconds)
            }
            return .quietWaiting(stalledSeconds: stalledSeconds)
        }

        return .activeProgress
    }

    // MARK: - Private parsing helpers

    private static func cleanedNonEmptyLines(from raw: String) -> [String] {
        raw.components(separatedBy: .newlines)
            .map { stripANSIEscapes($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func stripFooterChrome(from lines: [String], preserveDraftPrompt: Bool) -> [String] {
        var result = lines
        var strippedCount = 0
        while let last = result.last, strippedCount < 8 {
            if isHorizontalRule(last) || isStatusFooterLine(last) {
                result.removeLast()
                strippedCount += 1
                continue
            }
            if let promptText = extractPromptText(from: last) {
                if promptText.isEmpty || isPlaceholderPrompt(promptText) {
                    result.removeLast()
                    strippedCount += 1
                    continue
                }
                if !preserveDraftPrompt, strippedCount > 0 {
                    // Wait: a non-empty prompt immediately above the status footer with no output
                    // below it is either the last submitted prompt (waiting for reply) or a draft.
                    // Leave it in bodyLines so turn slicing sees it as the latest prompt boundary
                    // with zero output lines after it (which cleanly yields no error).
                    break
                }
            }
            break
        }
        return result
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        guard line.count >= 5 else { return false }
        let ruleChars = CharacterSet(charactersIn: "─━═-_ ")
        return line.unicodeScalars.allSatisfy { ruleChars.contains($0) }
    }

    private static func isStatusFooterLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.contains("? for shortcuts")
            || lower.contains("← for agents")
            || lower.contains("shift+tab to cycle")
            || lower.contains("bypass permissions")
            || lower.contains("f2 to view")
            || lower.contains("context left")
            || lower.contains("% context") {
            return true
        }
        // Codex bottom status bar: e.g. "gpt-5 default · /path/to/workspace · branch"
        // or wrapped continuation segment when the path wraps across two lines.
        if lower.contains(" · /") || lower.contains(" · ~/") {
            return true
        }
        if lower == "permissions: yolo mode" {
            return true
        }
        return false
    }

    private static func extractPromptText(from line: String) -> String? {
        for marker in ["›", "❯"] {
            if line == marker {
                return ""
            }
            if line.hasPrefix(marker + " ") {
                return String(line.dropFirst(marker.count + 1)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func isPlaceholderPrompt(_ text: String) -> Bool {
        let lower = text.lowercased()
        return placeholderInputPrefixes.contains { lower.hasPrefix($0) }
    }

    private static func isLikelyCodeOrDiffLine(_ line: String) -> Bool {
        if line.hasPrefix("@@ ") || line.hasPrefix("+++ ") || line.hasPrefix("--- ") {
            return true
        }
        if line.range(of: #"^\d+\s*[|:]\s+"#, options: .regularExpression) != nil {
            return true
        }
        if line.range(of: #"^[+-]\s+(?:if|let|var|func|return|guard|throw|catch|case|import)\b"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func matchesErrorLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        for prefix in directErrorLinePrefixes where lower.hasPrefix(prefix) {
            return true
        }

        // Normal narrative assistant bullets in Codex begin with "• ". Ignore narrative bullets
        // unless the bullet itself announces a reconnection failure or explicit error header.
        if line.hasPrefix("• ") {
            let bodyLower = String(lower.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            let isErrorBullet = bodyLower.hasPrefix("error")
                || bodyLower.hasPrefix("failed")
                || bodyLower.hasPrefix("reconnecting")
                || bodyLower.hasPrefix("stream disconnected")
                || bodyLower.hasPrefix("connection failed")
            if !isErrorBullet {
                return false
            }
        }

        return highConfidenceErrorPhrases.contains { lower.contains($0) }
    }

    private static func summarizeErrorLine(_ line: String) -> String {
        if line.count <= 160 {
            return line
        }
        return String(line.prefix(159)) + "…"
    }

    private static func stripANSIEscapes(_ text: String) -> String {
        replaceRegex(in: text, pattern: "\\u001B\\[[0-9;?]*[A-Za-z]", template: "")
    }

    private static func replaceRegex(in text: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

@MainActor
final class TerminalWatchdogController: NSObject, ObservableObject {
    struct WindowMonitorState: Equatable {
        let windowID: Int
        var enabledAt: Date
        var lastProgressAt: Date
        var lastProgressDigest: String?
        var lastCheckedAt: Date?
        var nextCheckAt: Date
        var statusText: String
        var lastActionSummary: String?
        var lastActionDetail: String?
        var retryCount: Int = 0
        var continueCount: Int = 0
    }

    struct Dependencies {
        var listWindows: @MainActor () -> [TerminalWindowSummary]?
        var readWindow: @MainActor (Int) -> TerminalTabObservation?
        var sendInput: @MainActor (Int, String) -> String?
        var syncMonitoredBadges: @MainActor (Set<Int>) -> Void
        var now: () -> Date
        var sleep: (TimeInterval) async -> Void

        static var noop: Dependencies {
            Dependencies(
                listWindows: { [] },
                readWindow: { _ in nil },
                sendInput: { _, _ in nil },
                syncMonitoredBadges: { _ in },
                now: { Date() },
                sleep: { seconds in
                    guard seconds > 0 else { return }
                    let nanos = UInt64((seconds * 1_000_000_000).rounded())
                    try? await Task.sleep(nanoseconds: nanos)
                }
            )
        }
    }

    @Published private(set) var terminalWindows: [TerminalWindowSummary] = []
    @Published private(set) var monitoredWindowIDs: Set<Int> = []
    @Published private(set) var monitorStates: [Int: WindowMonitorState] = [:]
    @Published private(set) var inFlightWindowIDs: Set<Int> = []

    let checkInterval: TimeInterval
    let stallTimeout: TimeInterval
    let stillnessConfirmDelay: TimeInterval
    let submitEnterDelay: TimeInterval

    private var dependencies: Dependencies
    private var tickTimer: Timer?
    private var listRefreshTimer: Timer?
    private var started = false
    private var stateRevisionByWindow: [Int: UInt64] = [:]

    init(
        dependencies: Dependencies = .noop,
        checkInterval: TimeInterval = TerminalHealthAnalyzer.checkInterval,
        stallTimeout: TimeInterval = TerminalHealthAnalyzer.stallTimeout,
        stillnessConfirmDelay: TimeInterval = TerminalHealthAnalyzer.stillnessConfirmDelay,
        submitEnterDelay: TimeInterval = TerminalHealthAnalyzer.submitEnterDelay
    ) {
        self.dependencies = dependencies
        self.checkInterval = checkInterval
        self.stallTimeout = stallTimeout
        self.stillnessConfirmDelay = stillnessConfirmDelay
        self.submitEnterDelay = submitEnterDelay
        super.init()
    }

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    func start() {
        guard !started else { return }
        started = true
        refreshWindowList()
        startListRefreshTimer()
        rescheduleTickTimer()
    }

    func stop() {
        started = false
        tickTimer?.invalidate()
        tickTimer = nil
        listRefreshTimer?.invalidate()
        listRefreshTimer = nil
    }

    func isMonitoring(_ windowID: Int) -> Bool {
        monitoredWindowIDs.contains(windowID)
    }

    var monitoredCount: Int {
        monitoredWindowIDs.count
    }

    var rootMenuTitle: String {
        monitoredWindowIDs.isEmpty ? "终端监控" : "终端监控（\(monitoredWindowIDs.count)）"
    }

    func menuStatusIcon(for windowID: Int) -> String {
        guard monitoredWindowIDs.contains(windowID) else {
            return "circle"
        }
        if inFlightWindowIDs.contains(windowID) {
            return "clock.arrow.circlepath"
        }
        if let state = monitorStates[windowID],
           (state.retryCount > 0 || state.continueCount > 0),
           state.statusText.contains("失败") {
            return "exclamationmark.triangle.fill"
        }
        return "checkmark.circle.fill"
    }

    func windowMenuLabel(for summary: TerminalWindowSummary) -> String {
        guard monitoredWindowIDs.contains(summary.windowID) else {
            return summary.menuTitle
        }
        if let state = monitorStates[summary.windowID], let action = state.lastActionSummary {
            return "\(summary.menuTitle) · \(action)"
        }
        return "\(summary.menuTitle) · 监控中"
    }

    func windowStatusDescription(for windowID: Int) -> String {
        guard monitoredWindowIDs.contains(windowID), let state = monitorStates[windowID] else {
            return "报错发「重试」· 卡 20 分钟发「继续」"
        }
        return state.statusText
    }

    func windowScheduleDescription(for windowID: Int) -> String? {
        guard monitoredWindowIDs.contains(windowID), let state = monitorStates[windowID] else {
            return nil
        }
        return "每 4 分钟检查 · 下次 \(Self.formatHourMinute(state.nextCheckAt))"
    }

    func refreshWindowList() {
        guard let summaries = dependencies.listWindows() else { return }
        if terminalWindows != summaries {
            terminalWindows = summaries
        }
        pruneClosedMonitoredWindows(liveSummaries: summaries)
    }

    func setMonitoring(_ enabled: Bool, for windowID: Int) {
        if enabled {
            guard !monitoredWindowIDs.contains(windowID) else { return }
            let now = dependencies.now()
            bumpRevision(for: windowID)
            monitoredWindowIDs.insert(windowID)
            monitorStates[windowID] = WindowMonitorState(
                windowID: windowID,
                enabledAt: now,
                lastProgressAt: now,
                lastProgressDigest: nil,
                lastCheckedAt: nil,
                nextCheckAt: now.addingTimeInterval(checkInterval),
                statusText: "正在建立监控基线…"
            )
            dependencies.syncMonitoredBadges(monitoredWindowIDs)
            rescheduleTickTimer()
            let revision = currentRevision(for: windowID)
            Task { @MainActor in
                await self.runSingleWindowCheck(windowID: windowID, expectedRevision: revision, isInitialBaseline: true)
            }
        } else {
            guard monitoredWindowIDs.contains(windowID) else { return }
            bumpRevision(for: windowID)
            monitoredWindowIDs.remove(windowID)
            monitorStates.removeValue(forKey: windowID)
            inFlightWindowIDs.remove(windowID)
            dependencies.syncMonitoredBadges(monitoredWindowIDs)
            rescheduleTickTimer()
        }
    }

    func disableAllMonitoring() {
        guard !monitoredWindowIDs.isEmpty else { return }
        for id in monitoredWindowIDs {
            bumpRevision(for: id)
        }
        monitoredWindowIDs.removeAll()
        monitorStates.removeAll()
        inFlightWindowIDs.removeAll()
        dependencies.syncMonitoredBadges([])
        rescheduleTickTimer()
    }

    func checkNow(windowID: Int) {
        if !monitoredWindowIDs.contains(windowID) {
            setMonitoring(true, for: windowID)
            return
        }
        guard !inFlightWindowIDs.contains(windowID) else { return }
        let now = dependencies.now()
        monitorStates[windowID]?.nextCheckAt = now.addingTimeInterval(checkInterval)
        rescheduleTickTimer()
        let revision = currentRevision(for: windowID)
        Task { @MainActor in
            await self.runSingleWindowCheck(windowID: windowID, expectedRevision: revision, isInitialBaseline: false)
        }
    }

    func checkAllMonitoredNow() {
        refreshWindowList()
        let targets = monitoredWindowIDs.sorted()
        for id in targets {
            checkNow(windowID: id)
        }
    }

    func triggerManualCommand(_ command: TerminalRecoveryCommand, for windowID: Int) {
        Task { @MainActor in
            await self.executeManualCommand(command, for: windowID)
        }
    }

    func evaluateDueChecks() async {
        refreshWindowList()
        let now = dependencies.now()
        let dueWindowIDs = monitoredWindowIDs.sorted().filter { id in
            guard !inFlightWindowIDs.contains(id),
                  let state = monitorStates[id] else { return false }
            return now.addingTimeInterval(0.5) >= state.nextCheckAt
        }
        for windowID in dueWindowIDs {
            guard monitoredWindowIDs.contains(windowID) else { continue }
            let scheduledBase = dependencies.now()
            monitorStates[windowID]?.nextCheckAt = scheduledBase.addingTimeInterval(checkInterval)
            let revision = currentRevision(for: windowID)
            await runSingleWindowCheck(windowID: windowID, expectedRevision: revision, isInitialBaseline: false)
        }
        rescheduleTickTimer()
    }

    // MARK: - Internal execution

    private func bumpRevision(for windowID: Int) {
        stateRevisionByWindow[windowID, default: 0] &+= 1
    }

    private func currentRevision(for windowID: Int) -> UInt64 {
        stateRevisionByWindow[windowID, default: 0]
    }

    private func pruneClosedMonitoredWindows(liveSummaries: [TerminalWindowSummary]) {
        guard !monitoredWindowIDs.isEmpty else { return }
        let liveIDs = Set(liveSummaries.map(\.windowID))
        let closed = monitoredWindowIDs.subtracting(liveIDs)
        guard !closed.isEmpty else { return }
        for id in closed {
            bumpRevision(for: id)
            monitoredWindowIDs.remove(id)
            monitorStates.removeValue(forKey: id)
            inFlightWindowIDs.remove(id)
        }
        dependencies.syncMonitoredBadges(monitoredWindowIDs)
        rescheduleTickTimer()
    }

    private func runSingleWindowCheck(
        windowID: Int,
        expectedRevision: UInt64,
        isInitialBaseline: Bool
    ) async {
        guard monitoredWindowIDs.contains(windowID),
              currentRevision(for: windowID) == expectedRevision,
              !inFlightWindowIDs.contains(windowID) else { return }

        inFlightWindowIDs.insert(windowID)
        defer {
            inFlightWindowIDs.remove(windowID)
        }

        guard let initial = dependencies.readWindow(windowID) else {
            refreshWindowList()
            if monitoredWindowIDs.contains(windowID),
               currentRevision(for: windowID) == expectedRevision {
                monitorStates[windowID]?.statusText = "未能读取终端内容，等待下次检查"
            }
            return
        }

        var confirmed: TerminalTabObservation?
        if !TerminalHealthAnalyzer.isIdleShell(initial),
           TerminalHealthAnalyzer.detectStoppedErrorReason(in: initial.contents) != nil {
            await dependencies.sleep(stillnessConfirmDelay)
            guard monitoredWindowIDs.contains(windowID),
                  currentRevision(for: windowID) == expectedRevision else { return }
            confirmed = dependencies.readWindow(windowID) ?? initial
        }

        let latest = confirmed ?? initial
        let checkTime = dependencies.now()
        guard var state = monitorStates[windowID],
              monitoredWindowIDs.contains(windowID),
              currentRevision(for: windowID) == expectedRevision else { return }

        let normalized = TerminalHealthAnalyzer.normalizedProgressText(from: latest.contents)

        let verdict: TerminalHealthVerdict
        if isInitialBaseline && state.lastProgressDigest == nil {
            // On initial enablement, immediately recover if the terminal is already sitting on a
            // stopped stream/API error; otherwise record the baseline snapshot and wait 4 minutes.
            if TerminalHealthAnalyzer.isIdleShell(latest) {
                verdict = .idleShell
            } else if let confirmed, confirmed.contents == initial.contents,
                      let reason = TerminalHealthAnalyzer.detectStoppedErrorReason(in: latest.contents) {
                verdict = TerminalHealthAnalyzer.hasUncommittedUserDraft(in: latest.contents)
                    ? .draftInInput
                    : .errorStopped(reason: reason)
            } else {
                verdict = .activeProgress
            }
        } else {
            verdict = computeVerdict(
                initial: initial,
                confirmed: confirmed,
                now: checkTime,
                state: state
            )
        }

        state.lastCheckedAt = checkTime
        state.nextCheckAt = checkTime.addingTimeInterval(checkInterval)

        switch verdict {
        case .idleShell:
            state.lastProgressAt = checkTime
            state.lastProgressDigest = normalized
            state.statusText = "空闲 Shell（待程序启动）"
            monitorStates[windowID] = state

        case .activeProgress:
            state.lastProgressAt = checkTime
            state.lastProgressDigest = normalized
            state.statusText = "正常运行 · 上次 \(Self.formatHourMinute(checkTime))"
            monitorStates[windowID] = state

        case .draftInInput:
            state.statusText = "输入框有未提交草稿，暂缓发送"
            monitorStates[windowID] = state

        case .quietWaiting(let stalledSeconds):
            let mins = max(1, Int((stalledSeconds / 60).rounded()))
            state.statusText = "静默 \(mins) 分钟 · 满 20 分钟发继续"
            monitorStates[windowID] = state

        case .errorStopped(let reason):
            monitorStates[windowID] = state
            let sendError = await deliverRecoveryCommand(.retry, to: windowID, expectedRevision: expectedRevision)
            guard monitoredWindowIDs.contains(windowID),
                  currentRevision(for: windowID) == expectedRevision,
                  var updated = monitorStates[windowID] else { return }
            let actionTime = dependencies.now()
            updated.nextCheckAt = actionTime.addingTimeInterval(checkInterval)
            if let sendError {
                updated.statusText = "发送「重试」失败"
                updated.lastActionDetail = "[\(Self.formatFullTimestamp(actionTime))] 发送「重试」失败：\(sendError)\n触发原因：\(reason)"
            } else {
                updated.retryCount += 1
                updated.lastProgressAt = actionTime
                if let postSend = dependencies.readWindow(windowID) {
                    updated.lastProgressDigest = TerminalHealthAnalyzer.normalizedProgressText(from: postSend.contents)
                }
                let hm = Self.formatHourMinute(actionTime)
                updated.lastActionSummary = "\(hm) 已发重试"
                updated.statusText = "\(hm) 报错已发「重试」"
                updated.lastActionDetail = "[\(Self.formatFullTimestamp(actionTime))] 检测到终端报错/断流，已自动发送「重试」。\n匹配内容：\(reason)"
            }
            monitorStates[windowID] = updated

        case .stalledTimeout(let stalledSeconds):
            monitorStates[windowID] = state
            let sendError = await deliverRecoveryCommand(.continueWork, to: windowID, expectedRevision: expectedRevision)
            guard monitoredWindowIDs.contains(windowID),
                  currentRevision(for: windowID) == expectedRevision,
                  var updated = monitorStates[windowID] else { return }
            let actionTime = dependencies.now()
            updated.nextCheckAt = actionTime.addingTimeInterval(checkInterval)
            let mins = max(20, Int((stalledSeconds / 60).rounded()))
            if let sendError {
                updated.statusText = "发送「继续」失败"
                updated.lastActionDetail = "[\(Self.formatFullTimestamp(actionTime))] 发送「继续」失败：\(sendError)"
            } else {
                updated.continueCount += 1
                updated.lastProgressAt = actionTime
                if let postSend = dependencies.readWindow(windowID) {
                    updated.lastProgressDigest = TerminalHealthAnalyzer.normalizedProgressText(from: postSend.contents)
                }
                let hm = Self.formatHourMinute(actionTime)
                updated.lastActionSummary = "\(hm) 已发继续"
                updated.statusText = "\(hm) 超时已发「继续」"
                updated.lastActionDetail = "[\(Self.formatFullTimestamp(actionTime))] 终端连续 \(mins) 分钟无实质输出进展，已自动发送「继续」。"
            }
            monitorStates[windowID] = updated
        }

        refreshWindowList()
        rescheduleTickTimer()
    }

    private func computeVerdict(
        initial: TerminalTabObservation,
        confirmed: TerminalTabObservation?,
        now: Date,
        state: WindowMonitorState
    ) -> TerminalHealthVerdict {
        if stallTimeout == TerminalHealthAnalyzer.stallTimeout {
            return TerminalHealthAnalyzer.evaluate(
                initial: initial,
                confirmed: confirmed,
                now: now,
                lastProgressAt: state.lastProgressAt,
                lastProgressDigest: state.lastProgressDigest
            )
        }
        // Custom stallTimeout hook used by fast unit tests.
        let latest = confirmed ?? initial
        if TerminalHealthAnalyzer.isIdleShell(latest) {
            return .idleShell
        }
        let normalized = TerminalHealthAnalyzer.normalizedProgressText(from: latest.contents)
        let stalledSeconds = max(0, now.timeIntervalSince(state.lastProgressAt))
        let tolerance = min(TerminalHealthAnalyzer.stallEvaluationTolerance, max(0, stallTimeout * 0.02))
        let reachedStall = stalledSeconds >= (stallTimeout - tolerance)

        if let confirmed, confirmed.contents != initial.contents {
            if let prev = state.lastProgressDigest, normalized == prev {
                return reachedStall ? .stalledTimeout(stalledSeconds: stalledSeconds) : .quietWaiting(stalledSeconds: stalledSeconds)
            }
            return .activeProgress
        }
        if let reason = TerminalHealthAnalyzer.detectStoppedErrorReason(in: latest.contents) {
            return TerminalHealthAnalyzer.hasUncommittedUserDraft(in: latest.contents) ? .draftInInput : .errorStopped(reason: reason)
        }
        if let prev = state.lastProgressDigest, normalized == prev {
            if reachedStall {
                return TerminalHealthAnalyzer.hasUncommittedUserDraft(in: latest.contents) ? .draftInInput : .stalledTimeout(stalledSeconds: stalledSeconds)
            }
            return .quietWaiting(stalledSeconds: stalledSeconds)
        }
        return .activeProgress
    }

    private func executeManualCommand(_ command: TerminalRecoveryCommand, for windowID: Int) async {
        guard let snapshot = dependencies.readWindow(windowID) else {
            refreshWindowList()
            return
        }
        let now = dependencies.now()
        if TerminalHealthAnalyzer.isIdleShell(snapshot) {
            if monitoredWindowIDs.contains(windowID) {
                monitorStates[windowID]?.statusText = "空闲 Shell，已跳过发送「\(command.rawValue)」"
                monitorStates[windowID]?.lastActionDetail = "[\(Self.formatFullTimestamp(now))] 当前终端仅处于空闲 Shell，未运行 Agent 或任务进程，已跳过发送「\(command.rawValue)」。"
            }
            return
        }

        let revision = currentRevision(for: windowID)
        let sendError = await deliverRecoveryCommand(command, to: windowID, expectedRevision: nil)
        let finishTime = dependencies.now()
        if monitoredWindowIDs.contains(windowID),
           currentRevision(for: windowID) == revision,
           var state = monitorStates[windowID] {
            if let sendError {
                state.statusText = "发送「\(command.rawValue)」失败"
                state.lastActionDetail = "[\(Self.formatFullTimestamp(finishTime))] 手动发送「\(command.rawValue)」失败：\(sendError)"
            } else {
                if command == .retry { state.retryCount += 1 } else { state.continueCount += 1 }
                state.lastProgressAt = finishTime
                state.nextCheckAt = finishTime.addingTimeInterval(checkInterval)
                if let post = dependencies.readWindow(windowID) {
                    state.lastProgressDigest = TerminalHealthAnalyzer.normalizedProgressText(from: post.contents)
                }
                let hm = Self.formatHourMinute(finishTime)
                state.lastActionSummary = "\(hm) 已发\(command.rawValue)"
                state.statusText = "\(hm) 手动已发「\(command.rawValue)」"
                state.lastActionDetail = "[\(Self.formatFullTimestamp(finishTime))] 已手动向终端发送「\(command.rawValue)」。"
            }
            monitorStates[windowID] = state
            rescheduleTickTimer()
        }
    }

    /// Sends the recovery text and follows up with a separate Enter keystroke after 250ms so
    /// raw-mode TUIs with paste-burst detection (such as OpenAI Codex and Claude Code) submit
    /// the prompt instead of leaving it uncommitted in the input box.
    private func deliverRecoveryCommand(
        _ command: TerminalRecoveryCommand,
        to windowID: Int,
        expectedRevision: UInt64?
    ) async -> String? {
        if let firstError = dependencies.sendInput(windowID, command.rawValue) {
            return firstError
        }
        await dependencies.sleep(submitEnterDelay)
        if let expectedRevision {
            guard monitoredWindowIDs.contains(windowID),
                  currentRevision(for: windowID) == expectedRevision else {
                return nil
            }
        }
        if let snapshot = dependencies.readWindow(windowID), TerminalHealthAnalyzer.isIdleShell(snapshot) {
            return nil
        }
        return dependencies.sendInput(windowID, "")
    }

    private func startListRefreshTimer() {
        listRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: 15, target: self, selector: #selector(handleListRefreshTimer), userInfo: nil, repeats: true)
        // Use .default mode so @Published updates never invalidate an open menu during tracking.
        RunLoop.main.add(timer, forMode: .default)
        listRefreshTimer = timer
    }

    @objc private func handleListRefreshTimer() {
        refreshWindowList()
    }

    private func rescheduleTickTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
        guard started, !monitoredWindowIDs.isEmpty else { return }
        let earliest = monitoredWindowIDs
            .compactMap { monitorStates[$0]?.nextCheckAt }
            .min() ?? dependencies.now().addingTimeInterval(checkInterval)
        let delay = max(0.2, earliest.timeIntervalSince(dependencies.now()))
        let timer = Timer(timeInterval: delay, target: self, selector: #selector(handleTickTimer), userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .default)
        tickTimer = timer
    }

    @objc private func handleTickTimer() {
        Task { @MainActor in
            await self.evaluateDueChecks()
        }
    }

    static func formatHourMinute(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = .current
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    static func formatFullTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = .current
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}
