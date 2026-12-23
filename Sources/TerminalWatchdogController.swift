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

struct TerminalTabTarget: Equatable {
    let windowID: Int
    let tty: String
    let sessionID: String?
    let agentProcess: String?

    init(
        windowID: Int,
        tty: String = "/dev/ttys000",
        sessionID: String? = nil,
        agentProcess: String? = nil
    ) {
        self.windowID = windowID
        self.tty = tty
        self.sessionID = sessionID
        self.agentProcess = agentProcess
    }
}

struct TerminalTabObservation: Equatable {
    let windowID: Int
    let tty: String
    let sessionID: String?
    let windowName: String
    let isBusy: Bool
    let processes: [String]
    let contents: String

    init(
        windowID: Int,
        tty: String = "/dev/ttys000",
        sessionID: String? = nil,
        windowName: String,
        isBusy: Bool,
        processes: [String],
        contents: String
    ) {
        self.windowID = windowID
        self.tty = tty
        self.sessionID = sessionID
        self.windowName = windowName
        self.isBusy = isBusy
        self.processes = processes
        self.contents = contents
    }

    var target: TerminalTabTarget {
        TerminalTabTarget(
            windowID: windowID,
            tty: tty,
            sessionID: sessionID,
            agentProcess: TerminalHealthAnalyzer.supportedRecoveryAgent(from: self)
        )
    }

    func matchesTargetSession(_ expected: TerminalTabTarget) -> Bool {
        guard windowID == expected.windowID,
              !tty.isEmpty,
              !expected.tty.isEmpty,
              tty == expected.tty,
              sessionID == expected.sessionID else {
            return false
        }
        return true
    }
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
    case quietNonAgent(processName: String, silentSeconds: TimeInterval)
    case errorStopped(reason: String)
    case stalledTimeout(stalledSeconds: TimeInterval)
}

enum TerminalHealthAnalyzer {
    static let checkInterval: TimeInterval = 4 * 60
    static let minimumCheckInterval: TimeInterval = 10
    static let maximumCheckInterval: TimeInterval = 24 * 60 * 60
    static let presetIntervals: [TimeInterval] = [60, 120, 240, 270, 300, 600]
    static let stallTimeout: TimeInterval = 20 * 60
    static let stallEvaluationTolerance: TimeInterval = 5
    static let stillnessConfirmDelay: TimeInterval = 1.5
    static let submitEnterDelay: TimeInterval = 0.25

    static func parseInterval(_ rawInput: String) -> TimeInterval? {
        let normalized = rawInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "．", with: ".")
            .replacingOccurrences(of: "。", with: ".")
        guard !normalized.isEmpty else { return nil }

        var totalSeconds: Double?

        if normalized.contains(":") {
            let parts = normalized.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2,
               let minutes = Double(parts[0].trimmingCharacters(in: .whitespaces)),
               let seconds = Double(parts[1].trimmingCharacters(in: .whitespaces)),
               minutes >= 0, seconds >= 0, seconds < 60 {
                totalSeconds = minutes * 60 + seconds
            } else if parts.count == 3,
                      let hours = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                      let minutes = Double(parts[1].trimmingCharacters(in: .whitespaces)),
                      let seconds = Double(parts[2].trimmingCharacters(in: .whitespaces)),
                      hours >= 0, minutes >= 0, minutes < 60, seconds >= 0, seconds < 60 {
                totalSeconds = hours * 3600 + minutes * 60 + seconds
            }
        } else if let plainMinutes = Double(normalized) {
            if plainMinutes.isFinite && plainMinutes > 0 {
                totalSeconds = plainMinutes * 60
            }
        } else if let shorthand = parseShorthandMinuteSecond(normalized) {
            totalSeconds = shorthand
        } else {
            totalSeconds = parseUnitLabeledDuration(normalized)
        }

        guard let value = totalSeconds, value.isFinite else { return nil }
        let rounded = value.rounded()
        guard rounded >= minimumCheckInterval && rounded <= maximumCheckInterval else {
            return nil
        }
        return rounded
    }

    static func formatInterval(_ seconds: TimeInterval) -> String {
        let total = max(1, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60

        var parts: [String] = []
        if hours > 0 {
            parts.append("\(hours) 小时")
        }
        if minutes > 0 {
            if secs > 0 || hours > 0 {
                parts.append("\(minutes) 分")
            } else {
                parts.append("\(minutes) 分钟")
            }
        }
        if secs > 0 || parts.isEmpty {
            parts.append("\(secs) 秒")
        }
        return parts.joined(separator: " ")
    }

    private static func parseShorthandMinuteSecond(_ text: String) -> Double? {
        let pattern = #"^(\d+)\s*(?:分钟|分|mins?|m)\s*(\d+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              let minRange = Range(match.range(at: 1), in: text),
              let secRange = Range(match.range(at: 2), in: text),
              let mins = Double(text[minRange]),
              let secs = Double(text[secRange]),
              secs < 60 else {
            return nil
        }
        return mins * 60 + secs
    }

    private static func parseUnitLabeledDuration(_ text: String) -> Double? {
        let tokenPattern = #"(\d+(?:\.\d+)?)\s*(小时|时|hours?|hrs?|h|分钟|分|minutes?|mins?|m|秒钟|秒|seconds?|secs?|s)"#
        guard let regex = try? NSRegularExpression(pattern: tokenPattern) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: nsRange)
        guard !matches.isEmpty else { return nil }

        // Ensure the entire input consists only of matched duration tokens and whitespace.
        var consumed = ""
        var sum: Double = 0
        for match in matches {
            guard let fullRange = Range(match.range(at: 0), in: text),
                  let numRange = Range(match.range(at: 1), in: text),
                  let unitRange = Range(match.range(at: 2), in: text),
                  let number = Double(text[numRange]) else {
                return nil
            }
            consumed += text[fullRange]
            let unit = String(text[unitRange])
            if ["小时", "时", "hour", "hours", "hr", "hrs", "h"].contains(unit) {
                sum += number * 3600
            } else if ["分钟", "分", "minute", "minutes", "min", "mins", "m"].contains(unit) {
                sum += number * 60
            } else {
                sum += number
            }
        }
        let strippedOriginal = text.components(separatedBy: .whitespaces).joined()
        let strippedConsumed = consumed.components(separatedBy: .whitespaces).joined()
        guard strippedOriginal == strippedConsumed else { return nil }
        return sum
    }

    private static let idleShellNames: Set<String> = [
        "login", "zsh", "-zsh", "bash", "-bash", "sh", "-sh",
        "fish", "-fish", "tcsh", "-tcsh", "csh", "-csh", "ksh", "-ksh"
    ]

    private static let supportedAgentNames: Set<String> = [
        "codex", "claude", "gemini", "agy", "antigravity", "opencode",
        "qoder", "qodercli", "codebuddy", "zcode", "cursor-agent",
        "droid", "crush", "copilot", "pi"
    ]

    private static let interactiveForegroundBlockers: Set<String> = [
        "ssh", "sshd", "scp", "sftp", "vim", "nvim", "vi", "nano", "emacs",
        "less", "more", "man", "top", "htop", "lldb", "gdb",
        "python", "python3", "irb", "psql", "mysql", "sqlite3", "redis-cli"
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

    static func canonicalSupportedAgentToken(_ raw: String) -> String? {
        let token = normalizedProcessToken(raw).lowercased()
        guard !token.isEmpty else { return nil }
        if supportedAgentNames.contains(token) {
            return token == "antigravity" ? "agy" : (token == "qodercli" ? "qoder" : token)
        }
        for prefix in ["codex-", "claude-", "qodercli-", "opencode-"] where token.hasPrefix(prefix) {
            let base = String(prefix.dropLast())
            return base == "qodercli" ? "qoder" : base
        }
        return nil
    }

    static func supportedRecoveryAgent(from observation: TerminalTabObservation) -> String? {
        guard let active = activeProcessName(from: observation.processes) else {
            return nil
        }
        let activeLower = active.lowercased()
        if interactiveForegroundBlockers.contains(activeLower) {
            return nil
        }
        for raw in observation.processes.reversed() {
            if let matched = canonicalSupportedAgentToken(raw) {
                return matched
            }
        }
        if activeLower == "node" || activeLower == "bun" {
            let titleLower = observation.windowName.lowercased()
            for candidate in supportedAgentNames where titleLower.contains(candidate) {
                return candidate == "qodercli" ? "qoder" : candidate
            }
            let contentLower = stripANSIEscapes(observation.contents).lowercased()
            if contentLower.contains("ask codex") || contentLower.contains("permissions: yolo mode") {
                return "codex"
            }
            if contentLower.contains("bypass permissions on") || contentLower.contains("claude code") {
                return "claude"
            }
            if contentLower.contains("gemini cli") {
                return "gemini"
            }
        }
        return nil
    }

    static func supportsAutoRecovery(_ observation: TerminalTabObservation) -> Bool {
        supportedRecoveryAgent(from: observation) != nil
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
        if hasInlineCompositionAttributesInPrompt(rawContents) {
            return true
        }
        let nonEmpty = cleanedNonEmptyLines(from: rawContents)
        let withoutChrome = stripFooterChrome(from: nonEmpty, preserveDraftPrompt: true)
        guard let lastLine = withoutChrome.last else { return false }
        if let promptBody = extractPromptText(from: lastLine) {
            if promptBody.isEmpty || isPlaceholderPrompt(promptBody) {
                return false
            }
            return true
        }
        // Check for multiline or soft-wrapped user drafts beneath the latest bottom prompt.
        let searchStart = max(0, withoutChrome.count - 12)
        for index in stride(from: withoutChrome.count - 2, through: searchStart, by: -1) {
            let candidate = withoutChrome[index]
            if isHorizontalRule(candidate) {
                break
            }
            if extractPromptText(from: candidate) != nil {
                let trailing = withoutChrome[(index + 1)...]
                let hasAgentTurnOutput = trailing.contains { line in
                    isAgentOutputOrStatusLine(line) || matchesErrorLine(line) || isHorizontalRule(line)
                }
                if !hasAgentTurnOutput {
                    return true
                }
                break
            }
        }
        return false
    }

    static func canSubmitPendingRecoveryEnter(
        in rawContents: String,
        sentCommand: TerminalRecoveryCommand
    ) -> Bool {
        if hasInlineCompositionAttributesInPrompt(rawContents) {
            return false
        }
        let nonEmpty = cleanedNonEmptyLines(from: rawContents)
        let withoutChrome = stripFooterChrome(from: nonEmpty, preserveDraftPrompt: true)
        guard let lastLine = withoutChrome.last else { return false }
        if let promptBody = extractPromptText(from: lastLine) {
            if promptBody.isEmpty || isPlaceholderPrompt(promptBody) {
                return true
            }
            return promptBody == sentCommand.rawValue
        }
        return !hasUncommittedUserDraft(in: rawContents)
    }

    static func isConfirmedRecoverableAgentScreen(_ rawContents: String) -> Bool {
        let nonEmpty = cleanedNonEmptyLines(from: rawContents)
        guard !nonEmpty.isEmpty else { return false }
        if hasUncommittedUserDraft(in: rawContents) {
            return false
        }
        let withoutChrome = stripFooterChrome(from: nonEmpty, preserveDraftPrompt: true)
        if let lastLine = withoutChrome.last,
           let promptBody = extractPromptText(from: lastLine),
           promptBody.isEmpty || isPlaceholderPrompt(promptBody) {
            return true
        }
        if detectStoppedErrorReason(in: rawContents) != nil {
            return true
        }
        return withoutChrome.suffix(6).contains { isAgentOutputOrStatusLine($0) }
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
        lastProgressDigest: String?,
        stallTimeoutOverride: TimeInterval? = nil
    ) -> TerminalHealthVerdict {
        let latest = confirmed ?? initial
        if isIdleShell(latest) {
            return .idleShell
        }

        let normalized = normalizedProgressText(from: latest.contents)
        let stalledSeconds = max(0, now.timeIntervalSince(lastProgressAt))
        let effectiveStallTimeout = stallTimeoutOverride ?? stallTimeout
        let tolerance = stallTimeoutOverride == nil
            ? stallEvaluationTolerance
            : min(stallEvaluationTolerance, max(0, effectiveStallTimeout * 0.02))
        let reachedStallTimeout = stalledSeconds >= (effectiveStallTimeout - tolerance)

        guard supportsAutoRecovery(latest) else {
            if let lastProgressDigest, normalized == lastProgressDigest {
                let proc = activeProcessName(from: latest.processes) ?? "进程"
                return .quietNonAgent(processName: proc, silentSeconds: stalledSeconds)
            }
            return .activeProgress
        }

        // If the raw screen text changed during the 1.5s confirmation window, the process is
        // actively streaming output or counting through its built-in automatic reconnect loop.
        if let confirmed, confirmed.contents != initial.contents {
            if let lastProgressDigest, normalized == lastProgressDigest {
                if reachedStallTimeout {
                    if hasUncommittedUserDraft(in: latest.contents) {
                        return .draftInInput
                    }
                    return isConfirmedRecoverableAgentScreen(latest.contents)
                        ? .stalledTimeout(stalledSeconds: stalledSeconds)
                        : .quietWaiting(stalledSeconds: stalledSeconds)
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
                return isConfirmedRecoverableAgentScreen(latest.contents)
                    ? .stalledTimeout(stalledSeconds: stalledSeconds)
                    : .quietWaiting(stalledSeconds: stalledSeconds)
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
        // Codex bottom status bar: e.g. "gpt-5 default · /path/to/workspace · branch" or "model · ~ · title"
        if lower.contains(" · /") || lower.contains(" · ~") {
            return true
        }
        if lower == "permissions: yolo mode" {
            return true
        }
        return false
    }

    private static func extractPromptText(from line: String) -> String? {
        for marker in ["›", "❯", "»", "＞"] {
            if line == marker {
                return ""
            }
            if line.hasPrefix(marker) {
                return String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        for asciiMarker in [">", "λ"] {
            if line == asciiMarker {
                return ""
            }
            if line.hasPrefix(asciiMarker + " ") || line.hasPrefix(asciiMarker + "\t") {
                return String(line.dropFirst(asciiMarker.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func hasInlineCompositionAttributesInPrompt(_ rawContents: String) -> Bool {
        let rawLines = rawContents.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rawLines.isEmpty else { return false }
        let tail = rawLines.suffix(10)
        // Check whether a prompt line in the bottom input region carries underline/reverse IME attributes.
        let imePattern = #"\u001B\[(?:[0-9;]*;)?(?:4|7|53)(?:;[0-9;]*|:[0-9:]*)?m"#
        for rawLine in tail.reversed() {
            let clean = stripANSIEscapes(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if isHorizontalRule(clean) || isStatusFooterLine(clean) {
                continue
            }
            if extractPromptText(from: clean) != nil {
                return rawLine.range(of: imePattern, options: .regularExpression) != nil
            }
            break
        }
        return false
    }

    private static func isAgentOutputOrStatusLine(_ line: String) -> Bool {
        for prefix in ["• ", "■ ", "✗ ", "✖ ", "❌", "└", "╭", "╰", "│"] where line.hasPrefix(prefix) {
            return true
        }
        if line.unicodeScalars.contains(where: { spinnerCharacters.contains($0) }) {
            return true
        }
        let lower = line.lowercased()
        if lower.contains("esc to interrupt")
            || lower.contains("ctrl+c to interrupt")
            || lower.hasPrefix("working (")
            || lower.hasPrefix("thinking (")
            || lower.hasPrefix("reconnecting") {
            return true
        }
        return false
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
        var boundTarget: TerminalTabTarget?
        var notifyOnly: Bool = false
        var checkInterval: TimeInterval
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
        var readTab: @MainActor (Int, String?) -> TerminalTabObservation?
        var sendTabInput: @MainActor (TerminalTabTarget, String) -> String?
        var syncMonitoredBadges: @MainActor (Set<Int>) -> Void
        var now: () -> Date
        var sleep: (TimeInterval) async -> Void

        init(
            listWindows: @escaping @MainActor () -> [TerminalWindowSummary]?,
            readTab: @escaping @MainActor (Int, String?) -> TerminalTabObservation?,
            sendTabInput: @escaping @MainActor (TerminalTabTarget, String) -> String?,
            syncMonitoredBadges: @escaping @MainActor (Set<Int>) -> Void,
            now: @escaping () -> Date,
            sleep: @escaping (TimeInterval) async -> Void
        ) {
            self.listWindows = listWindows
            self.readTab = readTab
            self.sendTabInput = sendTabInput
            self.syncMonitoredBadges = syncMonitoredBadges
            self.now = now
            self.sleep = sleep
        }

        init(
            listWindows: @escaping @MainActor () -> [TerminalWindowSummary]?,
            readWindow: @escaping @MainActor (Int) -> TerminalTabObservation?,
            sendInput: @escaping @MainActor (Int, String) -> String?,
            syncMonitoredBadges: @escaping @MainActor (Set<Int>) -> Void,
            now: @escaping () -> Date,
            sleep: @escaping (TimeInterval) async -> Void
        ) {
            self.init(
                listWindows: listWindows,
                readTab: { windowID, expectedTTY in
                    guard let obs = readWindow(windowID) else { return nil }
                    if let expectedTTY, obs.tty != expectedTTY {
                        return nil
                    }
                    return obs
                },
                sendTabInput: { target, text in
                    guard !target.tty.isEmpty else { return "缺少目标标签页身份" }
                    return sendInput(target.windowID, text)
                },
                syncMonitoredBadges: syncMonitoredBadges,
                now: now,
                sleep: sleep
            )
        }

        static var noop: Dependencies {
            Dependencies(
                listWindows: { [] },
                readTab: { _, _ in nil },
                sendTabInput: { _, _ in nil },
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
    @Published private(set) var customIntervalsByWindowID: [Int: TimeInterval] = [:]
    @Published private(set) var notifyOnlyWindowIDs: Set<Int> = []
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

    func effectiveCheckInterval(for windowID: Int) -> TimeInterval {
        customIntervalsByWindowID[windowID] ?? monitorStates[windowID]?.checkInterval ?? checkInterval
    }

    func intervalTitle(for windowID: Int) -> String {
        TerminalHealthAnalyzer.formatInterval(effectiveCheckInterval(for: windowID))
    }

    func setCheckInterval(_ interval: TimeInterval, for windowID: Int, enableMonitoring: Bool = true) {
        let clamped = min(
            TerminalHealthAnalyzer.maximumCheckInterval,
            max(TerminalHealthAnalyzer.minimumCheckInterval, interval.rounded())
        )
        customIntervalsByWindowID[windowID] = clamped
        if monitoredWindowIDs.contains(windowID), var state = monitorStates[windowID] {
            let now = dependencies.now()
            state.checkInterval = clamped
            let anchor = state.lastCheckedAt ?? now
            let candidate = anchor.addingTimeInterval(clamped)
            state.nextCheckAt = candidate > now ? candidate : now.addingTimeInterval(clamped)
            monitorStates[windowID] = state
            rescheduleTickTimer()
        } else if enableMonitoring {
            setMonitoring(true, for: windowID)
        }
    }

    var monitoredCount: Int {
        monitoredWindowIDs.count
    }

    var rootMenuTitle: String {
        monitoredWindowIDs.isEmpty ? "终端监控" : "终端监控（\(monitoredWindowIDs.count)）"
    }

    func isNotifyOnly(_ windowID: Int) -> Bool {
        notifyOnlyWindowIDs.contains(windowID)
    }

    func setNotifyOnly(_ enabled: Bool, for windowID: Int) {
        if enabled {
            notifyOnlyWindowIDs.insert(windowID)
        } else {
            notifyOnlyWindowIDs.remove(windowID)
        }
        monitorStates[windowID]?.notifyOnly = enabled
    }

    func menuStatusIcon(for windowID: Int) -> String {
        guard monitoredWindowIDs.contains(windowID) else {
            return "circle"
        }
        if inFlightWindowIDs.contains(windowID) {
            return "clock.arrow.circlepath"
        }
        if let state = monitorStates[windowID],
           state.statusText.contains("失败") || state.statusText.contains("已变更") {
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
        let intervalText = TerminalHealthAnalyzer.formatInterval(state.checkInterval)
        let hasSeconds = Int(state.checkInterval.rounded()) % 60 != 0
        let nextTime = hasSeconds
            ? Self.formatHourMinuteSecond(state.nextCheckAt)
            : Self.formatHourMinute(state.nextCheckAt)
        return "每 \(intervalText) · 下次 \(nextTime)"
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
            let windowInterval = effectiveCheckInterval(for: windowID)
            bumpRevision(for: windowID)
            monitoredWindowIDs.insert(windowID)
            monitorStates[windowID] = WindowMonitorState(
                windowID: windowID,
                boundTarget: nil,
                notifyOnly: notifyOnlyWindowIDs.contains(windowID),
                checkInterval: windowInterval,
                enabledAt: now,
                lastProgressAt: now,
                lastProgressDigest: nil,
                lastCheckedAt: nil,
                nextCheckAt: now.addingTimeInterval(windowInterval),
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
        let windowInterval = effectiveCheckInterval(for: windowID)
        monitorStates[windowID]?.nextCheckAt = now.addingTimeInterval(windowInterval)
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
            let windowInterval = effectiveCheckInterval(for: windowID)
            monitorStates[windowID]?.nextCheckAt = scheduledBase.addingTimeInterval(windowInterval)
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
        let liveIDs = Set(liveSummaries.map(\.windowID))
        customIntervalsByWindowID = customIntervalsByWindowID.filter { liveIDs.contains($0.key) }
        notifyOnlyWindowIDs = notifyOnlyWindowIDs.filter { liveIDs.contains($0) }
        guard !monitoredWindowIDs.isEmpty else { return }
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

        let existingBoundTarget = monitorStates[windowID]?.boundTarget
        guard let initial = dependencies.readTab(windowID, existingBoundTarget?.tty) else {
            refreshWindowList()
            if monitoredWindowIDs.contains(windowID),
               currentRevision(for: windowID) == expectedRevision,
               var state = monitorStates[windowID] {
                let failTime = dependencies.now()
                let windowInterval = effectiveCheckInterval(for: windowID)
                state.checkInterval = windowInterval
                state.lastCheckedAt = failTime
                state.nextCheckAt = failTime.addingTimeInterval(windowInterval)
                state.statusText = existingBoundTarget == nil
                    ? "读取终端失败，等待下次检查"
                    : "读取目标标签页失败或已切换，等待下次检查"
                state.lastActionDetail = "[\(Self.formatFullTimestamp(failTime))] 无法读取绑定标签页内容，已跳过本轮自动操作。"
                monitorStates[windowID] = state
                rescheduleTickTimer()
            }
            return
        }

        guard !initial.tty.isEmpty else {
            if monitoredWindowIDs.contains(windowID),
               currentRevision(for: windowID) == expectedRevision,
               var state = monitorStates[windowID] {
                let failTime = dependencies.now()
                let windowInterval = effectiveCheckInterval(for: windowID)
                state.checkInterval = windowInterval
                state.lastCheckedAt = failTime
                state.nextCheckAt = failTime.addingTimeInterval(windowInterval)
                state.statusText = "无法确认标签页身份失败，已暂停发送"
                state.lastActionDetail = "[\(Self.formatFullTimestamp(failTime))] 无法获取终端 TTY 身份，拒绝自动输入。"
                monitorStates[windowID] = state
                rescheduleTickTimer()
            }
            return
        }

        if let existingBoundTarget, !initial.matchesTargetSession(existingBoundTarget) {
            if monitoredWindowIDs.contains(windowID),
               currentRevision(for: windowID) == expectedRevision,
               var state = monitorStates[windowID] {
                let failTime = dependencies.now()
                let windowInterval = effectiveCheckInterval(for: windowID)
                state.checkInterval = windowInterval
                state.lastCheckedAt = failTime
                state.nextCheckAt = failTime.addingTimeInterval(windowInterval)
                state.statusText = "目标标签页会话已变更，已停止自动发送"
                state.lastActionDetail = "[\(Self.formatFullTimestamp(failTime))] 检测到标签页或底层会话身份与初始绑定不一致，已取消自动输入。"
                monitorStates[windowID] = state
                rescheduleTickTimer()
            }
            return
        }

        let activeTarget = TerminalTabTarget(
            windowID: windowID,
            tty: initial.tty,
            sessionID: existingBoundTarget?.sessionID ?? initial.sessionID,
            agentProcess: TerminalHealthAnalyzer.supportedRecoveryAgent(from: initial)
        )

        var confirmed: TerminalTabObservation?
        if !TerminalHealthAnalyzer.isIdleShell(initial),
           TerminalHealthAnalyzer.supportsAutoRecovery(initial),
           TerminalHealthAnalyzer.detectStoppedErrorReason(in: initial.contents) != nil {
            await dependencies.sleep(stillnessConfirmDelay)
            guard monitoredWindowIDs.contains(windowID),
                  currentRevision(for: windowID) == expectedRevision else { return }
            guard let secondRead = dependencies.readTab(windowID, activeTarget.tty) else {
                let failTime = dependencies.now()
                if var state = monitorStates[windowID] {
                    let windowInterval = effectiveCheckInterval(for: windowID)
                    state.boundTarget = state.boundTarget ?? activeTarget
                    state.checkInterval = windowInterval
                    state.lastCheckedAt = failTime
                    state.nextCheckAt = failTime.addingTimeInterval(windowInterval)
                    state.statusText = "复核读取终端失败，已取消发送"
                    state.lastActionDetail = "[\(Self.formatFullTimestamp(failTime))] 1.5 秒静止复核读取失败，已拒绝使用旧快照自动输入。"
                    monitorStates[windowID] = state
                }
                refreshWindowList()
                rescheduleTickTimer()
                return
            }
            guard secondRead.matchesTargetSession(activeTarget),
                  TerminalHealthAnalyzer.supportedRecoveryAgent(from: secondRead) == activeTarget.agentProcess else {
                let failTime = dependencies.now()
                if var state = monitorStates[windowID] {
                    let windowInterval = effectiveCheckInterval(for: windowID)
                    state.boundTarget = state.boundTarget ?? activeTarget
                    state.checkInterval = windowInterval
                    state.lastCheckedAt = failTime
                    state.nextCheckAt = failTime.addingTimeInterval(windowInterval)
                    state.statusText = "复核期间目标会话已变更，已取消发送"
                    state.lastActionDetail = "[\(Self.formatFullTimestamp(failTime))] 1.5 秒静止复核期间标签页或运行进程发生变化，已取消自动输入。"
                    monitorStates[windowID] = state
                }
                refreshWindowList()
                rescheduleTickTimer()
                return
            }
            confirmed = secondRead
        }

        let latest = confirmed ?? initial
        let checkTime = dependencies.now()
        guard var state = monitorStates[windowID],
              monitoredWindowIDs.contains(windowID),
              currentRevision(for: windowID) == expectedRevision else { return }

        if state.boundTarget == nil {
            state.boundTarget = activeTarget
        } else if var existing = state.boundTarget {
            existing = TerminalTabTarget(
                windowID: existing.windowID,
                tty: existing.tty,
                sessionID: existing.sessionID,
                agentProcess: TerminalHealthAnalyzer.supportedRecoveryAgent(from: latest)
            )
            state.boundTarget = existing
        }
        state.notifyOnly = notifyOnlyWindowIDs.contains(windowID)

        let normalized = TerminalHealthAnalyzer.normalizedProgressText(from: latest.contents)

        let verdict: TerminalHealthVerdict
        if isInitialBaseline && state.lastProgressDigest == nil {
            // On initial enablement, immediately recover only if a supported Agent is sitting on a
            // confirmed stopped stream/API error with an empty input box; otherwise record baseline.
            if TerminalHealthAnalyzer.isIdleShell(latest) {
                verdict = .idleShell
            } else if !TerminalHealthAnalyzer.supportsAutoRecovery(latest) {
                let proc = TerminalHealthAnalyzer.activeProcessName(from: latest.processes) ?? "进程"
                verdict = .quietNonAgent(processName: proc, silentSeconds: 0)
            } else if let confirmed, confirmed.contents == initial.contents,
                      let reason = TerminalHealthAnalyzer.detectStoppedErrorReason(in: latest.contents) {
                if TerminalHealthAnalyzer.hasUncommittedUserDraft(in: latest.contents) {
                    verdict = .draftInInput
                } else if TerminalHealthAnalyzer.isConfirmedRecoverableAgentScreen(latest.contents) {
                    verdict = .errorStopped(reason: reason)
                } else {
                    verdict = .activeProgress
                }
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

        let windowInterval = effectiveCheckInterval(for: windowID)
        state.checkInterval = windowInterval
        state.lastCheckedAt = checkTime
        state.nextCheckAt = checkTime.addingTimeInterval(windowInterval)

        let verifiedSendTarget = TerminalTabTarget(
            windowID: windowID,
            tty: latest.tty,
            sessionID: activeTarget.sessionID,
            agentProcess: TerminalHealthAnalyzer.supportedRecoveryAgent(from: latest)
        )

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
            state.statusText = state.notifyOnly
                ? "静默 \(mins) 分钟 · 仅提醒模式"
                : "静默 \(mins) 分钟 · 满 20 分钟发继续"
            monitorStates[windowID] = state

        case .quietNonAgent(let processName, let silentSeconds):
            if state.lastProgressDigest == nil {
                state.lastProgressAt = checkTime
                state.lastProgressDigest = normalized
            }
            let mins = Int((silentSeconds / 60).rounded())
            state.statusText = mins >= 1
                ? "\(processName) 静默 \(mins) 分钟（非受管 Agent，仅观察）"
                : "\(processName) 运行中（非受管 Agent，仅观察）"
            monitorStates[windowID] = state

        case .errorStopped(let reason):
            if state.notifyOnly {
                let hm = Self.formatHourMinute(checkTime)
                state.lastActionSummary = "\(hm) 待处理报错"
                state.statusText = "\(hm) 检测到报错（仅提醒，未自动输入）"
                state.lastActionDetail = "[\(Self.formatFullTimestamp(checkTime))] 检测到报错/断流（当前为仅提醒模式，未发送自动输入）：\n\(reason)"
                monitorStates[windowID] = state
                break
            }
            guard verifiedSendTarget.agentProcess != nil,
                  TerminalHealthAnalyzer.isConfirmedRecoverableAgentScreen(latest.contents) else {
                state.statusText = "检测到异常输出，但未确认输入框为空，暂缓自动输入"
                monitorStates[windowID] = state
                break
            }
            monitorStates[windowID] = state
            let sendError = await deliverRecoveryCommand(.retry, to: verifiedSendTarget, expectedRevision: expectedRevision)
            guard monitoredWindowIDs.contains(windowID),
                  currentRevision(for: windowID) == expectedRevision,
                  var updated = monitorStates[windowID] else { return }
            let actionTime = dependencies.now()
            let updatedInterval = effectiveCheckInterval(for: windowID)
            updated.checkInterval = updatedInterval
            updated.nextCheckAt = actionTime.addingTimeInterval(updatedInterval)
            if let sendError {
                updated.statusText = "发送「重试」失败"
                updated.lastActionDetail = "[\(Self.formatFullTimestamp(actionTime))] 发送「重试」失败：\(sendError)\n触发原因：\(reason)"
            } else {
                updated.retryCount += 1
                updated.lastProgressAt = actionTime
                if let postSend = dependencies.readTab(windowID, verifiedSendTarget.tty),
                   postSend.matchesTargetSession(verifiedSendTarget) {
                    updated.lastProgressDigest = TerminalHealthAnalyzer.normalizedProgressText(from: postSend.contents)
                }
                let hm = Self.formatHourMinute(actionTime)
                updated.lastActionSummary = "\(hm) 已发重试"
                updated.statusText = "\(hm) 报错已发「重试」"
                updated.lastActionDetail = "[\(Self.formatFullTimestamp(actionTime))] 检测到终端报错/断流，已自动发送「重试」。\n匹配内容：\(reason)"
            }
            monitorStates[windowID] = updated

        case .stalledTimeout(let stalledSeconds):
            let mins = max(20, Int((stalledSeconds / 60).rounded()))
            if state.notifyOnly {
                let hm = Self.formatHourMinute(checkTime)
                state.lastActionSummary = "\(hm) 静默超时提醒"
                state.statusText = "\(hm) 静默 \(mins) 分钟（仅提醒，未自动输入）"
                state.lastActionDetail = "[\(Self.formatFullTimestamp(checkTime))] 终端已静默 \(mins) 分钟（当前为仅提醒模式，未自动发送「继续」）。"
                monitorStates[windowID] = state
                break
            }
            guard verifiedSendTarget.agentProcess != nil,
                  TerminalHealthAnalyzer.isConfirmedRecoverableAgentScreen(latest.contents) else {
                state.statusText = "静默 \(mins) 分钟（未确认空输入框，仅提醒）"
                monitorStates[windowID] = state
                break
            }
            monitorStates[windowID] = state
            let sendError = await deliverRecoveryCommand(.continueWork, to: verifiedSendTarget, expectedRevision: expectedRevision)
            guard monitoredWindowIDs.contains(windowID),
                  currentRevision(for: windowID) == expectedRevision,
                  var updated = monitorStates[windowID] else { return }
            let actionTime = dependencies.now()
            let updatedInterval = effectiveCheckInterval(for: windowID)
            updated.checkInterval = updatedInterval
            updated.nextCheckAt = actionTime.addingTimeInterval(updatedInterval)
            if let sendError {
                updated.statusText = "发送「继续」失败"
                updated.lastActionDetail = "[\(Self.formatFullTimestamp(actionTime))] 发送「继续」失败：\(sendError)"
            } else {
                updated.continueCount += 1
                updated.lastProgressAt = actionTime
                if let postSend = dependencies.readTab(windowID, verifiedSendTarget.tty),
                   postSend.matchesTargetSession(verifiedSendTarget) {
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
        TerminalHealthAnalyzer.evaluate(
            initial: initial,
            confirmed: confirmed,
            now: now,
            lastProgressAt: state.lastProgressAt,
            lastProgressDigest: state.lastProgressDigest,
            stallTimeoutOverride: stallTimeout == TerminalHealthAnalyzer.stallTimeout ? nil : stallTimeout
        )
    }

    private func executeManualCommand(_ command: TerminalRecoveryCommand, for windowID: Int) async {
        let boundTTY = monitorStates[windowID]?.boundTarget?.tty
        guard let snapshot = dependencies.readTab(windowID, boundTTY), !snapshot.tty.isEmpty else {
            refreshWindowList()
            if monitoredWindowIDs.contains(windowID) {
                monitorStates[windowID]?.statusText = "读取终端失败，未发送「\(command.rawValue)」"
            }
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
        guard let agentProc = TerminalHealthAnalyzer.supportedRecoveryAgent(from: snapshot) else {
            if monitoredWindowIDs.contains(windowID) {
                monitorStates[windowID]?.statusText = "当前进程不支持自动恢复协议，已跳过发送"
                monitorStates[windowID]?.lastActionDetail = "[\(Self.formatFullTimestamp(now))] 当前前台进程并非受支持的 Agent，已拒绝注入「\(command.rawValue)」。"
            }
            return
        }
        if TerminalHealthAnalyzer.hasUncommittedUserDraft(in: snapshot.contents) {
            if monitoredWindowIDs.contains(windowID) {
                monitorStates[windowID]?.statusText = "输入框有未提交草稿，已跳过发送"
            }
            return
        }

        let target = TerminalTabTarget(
            windowID: windowID,
            tty: snapshot.tty,
            sessionID: monitorStates[windowID]?.boundTarget?.sessionID ?? snapshot.sessionID,
            agentProcess: agentProc
        )
        let revision = currentRevision(for: windowID)
        let sendError = await deliverRecoveryCommand(command, to: target, expectedRevision: nil)
        let finishTime = dependencies.now()
        if monitoredWindowIDs.contains(windowID),
           currentRevision(for: windowID) == revision,
           var state = monitorStates[windowID] {
            if let sendError {
                state.statusText = "发送「\(command.rawValue)」失败"
                state.lastActionDetail = "[\(Self.formatFullTimestamp(finishTime))] 手动发送「\(command.rawValue)」失败：\(sendError)"
            } else {
                if command == .retry { state.retryCount += 1 } else { state.continueCount += 1 }
                let updatedInterval = effectiveCheckInterval(for: windowID)
                state.checkInterval = updatedInterval
                state.lastProgressAt = finishTime
                state.nextCheckAt = finishTime.addingTimeInterval(updatedInterval)
                if let post = dependencies.readTab(windowID, target.tty),
                   post.matchesTargetSession(target) {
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

    /// Sends the recovery text and follows up with a separate Enter keystroke after 250ms only
    /// if the exact same tab, session, supported Agent process, and input box state remain valid.
    private func deliverRecoveryCommand(
        _ command: TerminalRecoveryCommand,
        to target: TerminalTabTarget,
        expectedRevision: UInt64?
    ) async -> String? {
        guard !target.tty.isEmpty, target.agentProcess != nil else {
            return "缺少已确认的受支持 Agent 标签页身份"
        }
        if let firstError = dependencies.sendTabInput(target, command.rawValue) {
            return firstError
        }
        await dependencies.sleep(submitEnterDelay)
        if let expectedRevision {
            guard monitoredWindowIDs.contains(target.windowID),
                  currentRevision(for: target.windowID) == expectedRevision else {
                return "监控状态已变更，已取消发送回车"
            }
        }
        guard let snapshot = dependencies.readTab(target.windowID, target.tty) else {
            return "提交回车前读取终端状态失败，已取消发送回车"
        }
        guard snapshot.matchesTargetSession(target) else {
            return "提交回车前标签页或会话身份已变化，已取消发送回车"
        }
        if TerminalHealthAnalyzer.isIdleShell(snapshot) {
            return "提交回车前进程已退出为空闲 Shell，已取消发送回车"
        }
        guard TerminalHealthAnalyzer.supportedRecoveryAgent(from: snapshot) == target.agentProcess else {
            return "提交回车前运行进程已变化，已取消发送回车"
        }
        guard TerminalHealthAnalyzer.canSubmitPendingRecoveryEnter(in: snapshot.contents, sentCommand: command) else {
            return "提交回车前检测到新的用户输入草稿，已取消发送回车"
        }
        return dependencies.sendTabInput(target, "")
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

    static func formatHourMinuteSecond(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = .current
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm:ss"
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
