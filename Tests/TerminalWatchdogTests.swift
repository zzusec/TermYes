import Foundation

@main
struct TerminalWatchdogTests {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    static func main() async {
        testProcessClassification()
        testIntervalParsingAndFormatting()
        testErrorDetectionAndFalsePositiveGuards()
        testDraftInputProtection()
        testTimerSpinnerNormalization()
        await testPerWindowWatchdogLifecycle()
        await testCustomPerWindowInterval270Seconds()
        await testAuditRegressionsTY07ToTY10()
        print("Terminal watchdog tests passed (per-window & per-TTY/session isolation, custom 4m30s intervals, SSE/502 disconnect retry, 1.5s active-reconnect & read-failure guards, multiline/IME/prompt draft protection, non-Agent silence exclusion, closed-window cleanup).")
    }

    static func testIntervalParsingAndFormatting() {
        let valid270Inputs = [
            "4分30秒", "4分钟30秒", "4 分 30 秒", "4分30",
            "4:30", "4：30", "04:30",
            "4m30s", "4m 30s", "4min 30sec", "4m30",
            "4.5", "4.5m", "4.5分", "4.5分钟",
            "270s", "270秒", "270 sec"
        ]
        for input in valid270Inputs {
            expect(TerminalHealthAnalyzer.parseInterval(input) == 270,
                   "Input '\(input)' must parse to 270 seconds, got \(String(describing: TerminalHealthAnalyzer.parseInterval(input)))")
        }
        expect(TerminalHealthAnalyzer.formatInterval(270) == "4 分 30 秒",
               "270s must format as '4 分 30 秒', got \(TerminalHealthAnalyzer.formatInterval(270))")
        expect(TerminalHealthAnalyzer.formatInterval(240) == "4 分钟",
               "240s must format as '4 分钟', got \(TerminalHealthAnalyzer.formatInterval(240))")
        expect(TerminalHealthAnalyzer.parseInterval("1:05:30") == 3930,
               "1:05:30 must parse to 3930 seconds")
        for invalid in ["", "0", "5s", "4:99", "abc", "-3", "25h"] {
            expect(TerminalHealthAnalyzer.parseInterval(invalid) == nil,
                   "Invalid interval '\(invalid)' must be rejected")
        }
    }

    static func testProcessClassification() {
        expect(TerminalHealthAnalyzer.activeProcessName(from: ["login", "-zsh"]) == nil,
               "Login + -zsh must classify as an idle shell")
        expect(TerminalHealthAnalyzer.activeProcessName(from: ["login", "/bin/zsh", "bash"]) == nil,
               "Nested plain shells without an active job must classify as idle shell")
        expect(TerminalHealthAnalyzer.activeProcessName(from: ["login", "-zsh", "/Users/hx10/.local/bin/codex"]) == "codex",
               "Codex executable path must resolve to active process 'codex'")
        expect(TerminalHealthAnalyzer.activeProcessName(from: ["login", "-zsh", "claude"]) == "claude",
               "Claude must resolve as active process")

        let idleSummary = TerminalWindowSummary(
            windowID: 10,
            badgeNumber: 1,
            badgeLabel: "①",
            windowName: "hx10 — -zsh",
            isBusy: false,
            processes: ["login", "-zsh"]
        )
        expect(idleSummary.menuTitle == "① zsh（空闲）", "Idle shell menu title must indicate idle zsh: got \(idleSummary.menuTitle)")

        let codexSummary = TerminalWindowSummary(
            windowID: 11,
            badgeNumber: 2,
            badgeLabel: "②",
            windowName: "codex",
            isBusy: true,
            processes: ["login", "-zsh", "codex"]
        )
        expect(codexSummary.menuTitle == "② codex", "Active Codex window must show badge + process name")
    }

    static func testErrorDetectionAndFalsePositiveGuards() {
        // 1. Exact Codex SSE idle-timeout disconnect from user's screenshot.
        let codexDisconnectScreen = """
        >_ OpenAI Codex (v0.178.0)
           ~
        permissions: YOLO mode

        › 你好

        ■ stream disconnected before completion: idle timeout waiting for SSE

        › Ask Codex to do anything
          gpt-5.4 xhigh · ~
          ← for agents · ? for shortcuts
        """
        let reason1 = TerminalHealthAnalyzer.detectStoppedErrorReason(in: codexDisconnectScreen)
        expect(reason1?.contains("stream disconnected before completion") == true,
               "Must detect Codex SSE disconnect error: got \(String(describing: reason1))")

        // 2. Historical error followed by a successful retry turn must NOT re-trigger.
        let recoveredScreen = """
        >_ OpenAI Codex (v0.178.0)
           ~
        permissions: YOLO mode

        › 你好

        ■ stream disconnected before completion: idle timeout waiting for SSE

        › 重试

        • 你好！连接已恢复，我已经继续执行并完成所有检查。

        › Ask Codex to do anything
          gpt-5.4 xhigh · ~
          ← for agents · ? for shortcuts
        """
        expect(TerminalHealthAnalyzer.detectStoppedErrorReason(in: recoveredScreen) == nil,
               "Recovered turn after '› 重试' must isolate and ignore older error above it")

        // 3. Narrative assistant output mentioning error phrases must NOT false-positive.
        let narrativeMentionScreen = """
        › 帮我修复断流重连逻辑

        • 已修复 stream disconnected before completion 与 network error 的单测，24 项全部通过。

        › Ask Codex to do anything
          ? for shortcuts
        """
        expect(TerminalHealthAnalyzer.detectStoppedErrorReason(in: narrativeMentionScreen) == nil,
               "Assistant summary bullet mentioning error terms must not trigger false retry")

        // 4. Repeated disconnect AFTER '› 重试' MUST trigger again.
        let secondDisconnectScreen = """
        › 你好
        ■ stream disconnected before completion: idle timeout waiting for SSE
        › 重试
        ■ stream disconnected before completion: idle timeout waiting for SSE
        › Ask Codex to do anything
          ? for shortcuts
        """
        expect(TerminalHealthAnalyzer.detectStoppedErrorReason(in: secondDisconnectScreen) != nil,
               "A fresh error occurring after '› 重试' must be detected for another retry")

        // 5. Generic API / 529 overloaded / ECONNRESET errors without Codex prompt markers.
        let claudeOverloadScreen = """
        ────────────────────────────────────────
        API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
        ────────────────────────────────────────
        ❯
          ⏵⏵ bypass permissions on (shift+tab to cycle)
        """
        expect(TerminalHealthAnalyzer.detectStoppedErrorReason(in: claudeOverloadScreen)?.contains("529") == true,
               "Claude 529 overloaded_error must be detected")

        // 6. Codex HTTP 502 with home '~' footer bar.
        let codex502HomeFooter = """
        › 你好
        ■ stream disconnected before completion: idle timeout waiting for SSE
        › 工程师
        › 重试
        ■ stream disconnected before completion: TMT: failed (HTTP 502)
        › Ask Codex to do anything
          tmt/gpt-6.1-sol xhigh · ~ · 你好
          ← for agents · ? for shortcuts
        """
        expect(TerminalHealthAnalyzer.detectStoppedErrorReason(in: codex502HomeFooter)?.contains("HTTP 502") == true,
               "Must detect latest HTTP 502 stream disconnect above '~' status footer")
    }

    static func testDraftInputProtection() {
        let emptyCodexPrompt = """
        › 你好
        ■ stream disconnected before completion: idle timeout waiting for SSE
        › Ask Codex to do anything
          ? for shortcuts
        """
        expect(!TerminalHealthAnalyzer.hasUncommittedUserDraft(in: emptyCodexPrompt),
               "Placeholder prompt must not be treated as a user draft")

        let activeUserDraft = """
        › 你好
        ■ stream disconnected before completion: idle timeout waiting for SSE
        › 帮我切换成另一个方案先别重试
          ? for shortcuts
        """
        expect(TerminalHealthAnalyzer.hasUncommittedUserDraft(in: activeUserDraft),
               "Non-placeholder text sitting in the bottom input prompt must be protected as a user draft")
        expect(TerminalHealthAnalyzer.hasUncommittedUserDraft(in: "› 第一行草稿\n第二行草稿"),
               "TY-09: Multiline draft must be detected")
        expect(TerminalHealthAnalyzer.hasUncommittedUserDraft(in: "❯ 超长折行草稿第一行内容\n折行到第二行的内容"),
               "TY-09: Soft-wrapped draft must be detected")
        expect(TerminalHealthAnalyzer.hasUncommittedUserDraft(in: "> 尚未提交的草稿"),
               "TY-09: '>' prompt draft must be detected")
        expect(TerminalHealthAnalyzer.hasUncommittedUserDraft(in: "» 尚未提交的草稿"),
               "TY-09: '»' prompt draft must be detected")
        expect(TerminalHealthAnalyzer.hasUncommittedUserDraft(in: "› 重试"),
               "TY-09: User-typed '重试' before send must be protected as a draft")
        expect(TerminalHealthAnalyzer.hasUncommittedUserDraft(in: "› 继续"),
               "TY-09: User-typed '继续' before send must be protected as a draft")
        expect(TerminalHealthAnalyzer.hasUncommittedUserDraft(in: "› \u{001B}[4mni hao\u{001B}[24m"),
               "TY-09: ANSI underlined IME preedit composition must be protected as a draft")
        expect(TerminalHealthAnalyzer.canSubmitPendingRecoveryEnter(in: "› 重试", sentCommand: .retry),
               "TY-09: Pending exact '重试' sent by watchdog may receive trailing Enter")
        expect(!TerminalHealthAnalyzer.canSubmitPendingRecoveryEnter(in: "› 用户刚刚输入的新草稿", sentCommand: .retry),
               "TY-09: New user draft must block trailing Enter")
        expect(!TerminalHealthAnalyzer.canSubmitPendingRecoveryEnter(in: "› 重试 补充内容", sentCommand: .retry),
               "TY-09: Edited prompt must block trailing Enter")
    }

    static func testTimerSpinnerNormalization() {
        let frameA = """
        › 编译全量工程
        ⠋ • Working (4m 02s • esc to interrupt)
        """
        let frameB = """
        › 编译全量工程
        ⠧ • Working (20m 15s • esc to interrupt)
        """
        expect(
            TerminalHealthAnalyzer.normalizedProgressText(from: frameA)
                == TerminalHealthAnalyzer.normalizedProgressText(from: frameB),
            "Pure spinner + elapsed timer ticks without new output must normalize identically"
        )
    }

    @MainActor
    static func testPerWindowWatchdogLifecycle() async {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var liveWindows: [TerminalWindowSummary] = [
            TerminalWindowSummary(windowID: 101, badgeNumber: 1, badgeLabel: "①", windowName: "codex-1", isBusy: true, processes: ["login", "-zsh", "codex"]),
            TerminalWindowSummary(windowID: 102, badgeNumber: 2, badgeLabel: "②", windowName: "codex-2", isBusy: true, processes: ["login", "-zsh", "codex"]),
            TerminalWindowSummary(windowID: 103, badgeNumber: 3, badgeLabel: "③", windowName: "zsh", isBusy: false, processes: ["login", "-zsh"])
        ]

        var observations: [Int: [TerminalTabObservation]] = [
            101: [
                TerminalTabObservation(
                    windowID: 101,
                    windowName: "codex-1",
                    isBusy: true,
                    processes: ["login", "-zsh", "codex"],
                    contents: "› 任务一\n• 正在分析目录结构…\n• Working (2s • esc to interrupt)"
                )
            ],
            // Window 102 has an error, but we will NOT enable monitoring on 102 to verify strict per-window isolation!
            102: [
                TerminalTabObservation(
                    windowID: 102,
                    windowName: "codex-2",
                    isBusy: true,
                    processes: ["login", "-zsh", "codex"],
                    contents: "› 你好\n■ stream disconnected before completion: idle timeout waiting for SSE\n› Ask Codex to do anything"
                )
            ],
            103: [
                TerminalTabObservation(
                    windowID: 103,
                    windowName: "zsh",
                    isBusy: false,
                    processes: ["login", "-zsh"],
                    contents: "hx10@m5 ~ %"
                )
            ]
        ]

        var readCursor: [Int: Int] = [:]
        var sentInputs: [(windowID: Int, text: String, at: Date)] = []
        var syncedBadges: Set<Int> = []

        func readSnapshot(_ id: Int) -> TerminalTabObservation? {
            guard let queue = observations[id], !queue.isEmpty else { return nil }
            let idx = min(readCursor[id, default: 0], queue.count - 1)
            readCursor[id] = idx + 1
            return queue[idx]
        }

        func setSnapshotQueue(_ id: Int, _ items: [TerminalTabObservation]) {
            observations[id] = items
            readCursor[id] = 0
        }

        let controller = TerminalWatchdogController(
            dependencies: .init(
                listWindows: { liveWindows },
                readWindow: { readSnapshot($0) },
                sendInput: { wid, text in
                    sentInputs.append((wid, text, now))
                    return nil
                },
                syncMonitoredBadges: { syncedBadges = $0 },
                now: { now },
                sleep: { _ in }
            )
        )
        controller.refreshWindowList()
        expect(controller.terminalWindows.count == 3, "Must list all 3 user terminal windows")

        // Enable monitoring ONLY on window 101 (①) and idle shell 103 (③); leave 102 (②) unmonitored.
        controller.setMonitoring(true, for: 101)
        controller.setMonitoring(true, for: 103)
        try? await Task.sleep(nanoseconds: 20_000_000)

        expect(syncedBadges == [101, 103], "Monitored badge set must match enabled window IDs")
        expect(sentInputs.isEmpty, "Initial healthy baseline must not send any recovery command")

        // +4 minutes: Window 101 is actively reconnecting (screen changes between initial and 1.5s confirm read).
        now = now.addingTimeInterval(240)
        setSnapshotQueue(101, [
            TerminalTabObservation(
                windowID: 101,
                windowName: "codex-1",
                isBusy: true,
                processes: ["login", "-zsh", "codex"],
                contents: "› 任务一\n• Reconnecting... waiting for network (2s • esc to interrupt)\n  └ Connection failed: error sending request"
            ),
            TerminalTabObservation(
                windowID: 101,
                windowName: "codex-1",
                isBusy: true,
                processes: ["login", "-zsh", "codex"],
                contents: "› 任务一\n• Reconnecting... waiting for network (4s • esc to interrupt)\n  └ Connection failed: error sending request"
            )
        ])
        await controller.evaluateDueChecks()
        expect(sentInputs.isEmpty, "Must NOT interrupt Codex while its built-in Reconnecting timer is actively ticking")

        // +4 minutes (t = 8m): Window 101 has now stopped on SSE idle timeout disconnect (still across 1.5s confirm).
        now = now.addingTimeInterval(240)
        let disconnectedObs = TerminalTabObservation(
            windowID: 101,
            windowName: "codex-1",
            isBusy: true,
            processes: ["login", "-zsh", "codex"],
            contents: """
            >_ OpenAI Codex (v0.178.0)
            permissions: YOLO mode
            › 任务一
            ■ stream disconnected before completion: idle timeout waiting for SSE
            › Ask Codex to do anything
              ? for shortcuts
            """
        )
        setSnapshotQueue(101, [disconnectedObs, disconnectedObs])
        await controller.evaluateDueChecks()

        expect(sentInputs.count == 2, "Stopped SSE error must send two-step '重试' + Enter submission: got \(sentInputs)")
        expect(sentInputs[0].windowID == 101 && sentInputs[0].text == "重试", "First step must send '重试' to window 101")
        expect(sentInputs[1].windowID == 101 && sentInputs[1].text == "", "Second step must send trailing Enter '' to submit in raw-mode TUI")
        expect(!sentInputs.contains { $0.windowID == 102 }, "Unmonitored window 102 must NEVER be touched")
        expect(controller.monitorStates[101]?.retryCount == 1, "Retry counter must increment to 1")

        // +4 minutes (t = 12m): Retry succeeded, new normal output appeared below '› 重试', then stalled.
        sentInputs.removeAll()
        let postRetryScreen = TerminalTabObservation(
            windowID: 101,
            windowName: "codex-1",
            isBusy: true,
            processes: ["login", "-zsh", "codex"],
            contents: """
            › 任务一
            ■ stream disconnected before completion: idle timeout waiting for SSE
            › 重试
            • 已完成第一阶段重构，准备进入下一阶段。
            › Ask Codex to do anything
              ? for shortcuts
            """
        )
        setSnapshotQueue(101, [postRetryScreen])
        now = now.addingTimeInterval(240)
        await controller.evaluateDueChecks()
        expect(sentInputs.isEmpty, "New output after '› 重试' must reset progress baseline without re-sending retry")

        // Now keep window 101 completely unchanged for 4m, 8m, 12m, 16m -> still < 20m, must NOT send '继续' yet.
        for step in 1...4 {
            now = now.addingTimeInterval(240)
            await controller.evaluateDueChecks()
            expect(sentInputs.isEmpty, "Stalled for \(step * 4)m (< 20m) must not send '继续' prematurely")
        }
        expect(controller.monitorStates[101]?.statusText.contains("16 分钟") == true,
               "Status at 16m must report 16 minutes of silence: got \(String(describing: controller.monitorStates[101]?.statusText))")

        // At 5th interval (+4m => 20m total stalled, even with -0.3s timer jitter = 1199.7s): MUST send '继续' + Enter!
        // Meanwhile idle shell window 103 has also been unchanged for >20m, and must NOT receive anything!
        now = now.addingTimeInterval(239.7)
        await controller.evaluateDueChecks()

        expect(sentInputs.count == 2, "20-minute stall on window 101 must send two-step '继续' + Enter, while skipping idle shell 103: got \(sentInputs)")
        expect(sentInputs[0].windowID == 101 && sentInputs[0].text == "继续", "20m stall must send '继续' to window 101")
        expect(sentInputs[1].windowID == 101 && sentInputs[1].text == "", "20m stall must follow up with Enter ''")
        expect(!sentInputs.contains { $0.windowID == 103 }, "Idle zsh window 103 must NEVER receive '继续'")
        expect(controller.monitorStates[101]?.continueCount == 1, "Continue counter must increment to 1")

        // Closing window 101 must automatically prune its monitoring state and update badges.
        liveWindows.removeAll { $0.windowID == 101 }
        controller.refreshWindowList()
        expect(!controller.isMonitoring(101), "Closed window 101 must be removed from monitored set")
        expect(syncedBadges == [103], "Badge sync must reflect remaining live monitored windows")

        controller.disableAllMonitoring()
        expect(controller.monitoredCount == 0 && syncedBadges.isEmpty, "disableAllMonitoring must clear all monitored windows and badges")
    }

    @MainActor
    static func testCustomPerWindowInterval270Seconds() async {
        var now = Date(timeIntervalSince1970: 1_800_100_000)
        let win3 = TerminalWindowSummary(
            windowID: 10998,
            badgeNumber: 3,
            badgeLabel: "③",
            windowName: "codex",
            isBusy: true,
            processes: ["login", "-zsh", "codex"]
        )
        var currentScreen = "› 任务开始\n• 正在运行阶段 1\n› Ask Codex to do anything"
        var sentInputs: [String] = []

        let controller = TerminalWatchdogController(
            dependencies: .init(
                listWindows: { [win3] },
                readWindow: { id in
                    TerminalTabObservation(
                        windowID: id,
                        windowName: "codex",
                        isBusy: true,
                        processes: ["login", "-zsh", "codex"],
                        contents: currentScreen
                    )
                },
                sendInput: { _, text in
                    sentInputs.append(text)
                    return nil
                },
                syncMonitoredBadges: { _ in },
                now: { now },
                sleep: { _ in }
            )
        )
        controller.refreshWindowList()

        // Configure window ③ with custom interval 4m30s (270s) -> automatically enables monitoring.
        controller.setCheckInterval(270, for: 10998, enableMonitoring: true)
        try? await Task.sleep(nanoseconds: 20_000_000)

        expect(controller.isMonitoring(10998), "setCheckInterval(..., enableMonitoring: true) must enable window ③")
        expect(controller.effectiveCheckInterval(for: 10998) == 270, "Window ③ interval must be 270s")
        expect(controller.intervalTitle(for: 10998) == "4 分 30 秒", "Interval title must render '4 分 30 秒'")
        expect(controller.windowScheduleDescription(for: 10998)?.contains("每 4 分 30 秒") == true,
               "Schedule line must display 4m30s cadence")

        // Suppose an HTTP 502 disconnect occurs; at +240s (4m00s), the 4m30s timer must NOT fire yet.
        currentScreen = "› 任务开始\n■ stream disconnected before completion: TMT: failed (HTTP 502)\n› Ask Codex to do anything"
        now = now.addingTimeInterval(240)
        await controller.evaluateDueChecks()
        expect(sentInputs.isEmpty, "4m30s schedule must NOT trigger early at 4m00s")

        // At +30s more (total 270s = 4m30s), the check MUST fire and send '重试' + ''.
        now = now.addingTimeInterval(30)
        await controller.evaluateDueChecks()
        expect(sentInputs == ["重试", ""], "4m30s schedule must trigger at 270s and submit '重试' + Enter: got \(sentInputs)")
    }

    @MainActor
    static func testAuditRegressionsTY07ToTY10() async {
        let start = Date(timeIntervalSince1970: 1_850_000_000)
        let summary = TerminalWindowSummary(
            windowID: 201, badgeNumber: 1, badgeLabel: "①",
            windowName: "codex", isBusy: true, processes: ["login", "-zsh", "codex"]
        )
        let errorText = "› 检查任务\n■ stream disconnected before completion\n›"

        // TY-10: Quiet non-Agent processes (sleep, swiftc, ssh, vim, custom stdin reader) never receive auto-recovery.
        for nonAgent in ["sleep", "swiftc", "ssh", "vim", "my-stdin-reader", "node"] {
            let obs = TerminalTabObservation(
                windowID: 201, tty: "/dev/ttys010", sessionID: "100:1",
                windowName: nonAgent, isBusy: true,
                processes: ["login", "-zsh", nonAgent],
                contents: "running a normal quiet job\nConnection refused"
            )
            let verdict = TerminalHealthAnalyzer.evaluate(
                initial: obs, confirmed: obs,
                now: start.addingTimeInterval(1205),
                lastProgressAt: start,
                lastProgressDigest: TerminalHealthAnalyzer.normalizedProgressText(from: obs.contents)
            )
            if case .quietNonAgent = verdict {} else {
                expect(false, "TY-10: Non-Agent '\(nonAgent)' must evaluate to .quietNonAgent, got \(verdict)")
            }
        }

        // TY-08a: Confirmation read failure (1.5s read returns nil) must NOT fall back to initial or send anything.
        var confirmFailReads = 0
        var confirmFailSends: [String] = []
        let confirmFail = TerminalWatchdogController(dependencies: .init(
            listWindows: { [summary] },
            readTab: { _, _ in
                confirmFailReads += 1
                return confirmFailReads == 1
                    ? TerminalTabObservation(windowID: 201, tty: "/dev/ttys011", sessionID: "11:1",
                                             windowName: "codex", isBusy: true,
                                             processes: ["login", "-zsh", "codex"], contents: errorText)
                    : nil
            },
            sendTabInput: { _, text in confirmFailSends.append(text); return nil },
            syncMonitoredBadges: { _ in }, now: { start }, sleep: { _ in }
        ))
        confirmFail.setMonitoring(true, for: 201)
        for _ in 0..<50 { await Task.yield() }
        expect(confirmFailSends.isEmpty, "TY-08: Failed 1.5s confirm read must send zero inputs, got \(confirmFailSends)")
        expect(confirmFail.monitorStates[201]?.statusText.contains("失败") == true,
               "TY-08: Failed 1.5s confirm read must surface failure status")
        expect(confirmFail.menuStatusIcon(for: 201) == "exclamationmark.triangle.fill",
               "TY-08: Failed read must show warning icon")
        confirmFail.disableAllMonitoring()

        // TY-08b: Pre-Enter read failure (250ms read returns nil) must NOT send trailing Enter.
        var preEnterReads = 0
        var preEnterSends: [String] = []
        let preEnterFail = TerminalWatchdogController(dependencies: .init(
            listWindows: { [summary] },
            readTab: { _, _ in
                preEnterReads += 1
                return preEnterReads <= 2
                    ? TerminalTabObservation(windowID: 201, tty: "/dev/ttys012", sessionID: "12:1",
                                             windowName: "codex", isBusy: true,
                                             processes: ["login", "-zsh", "codex"], contents: errorText)
                    : nil
            },
            sendTabInput: { _, text in preEnterSends.append(text); return nil },
            syncMonitoredBadges: { _ in }, now: { start }, sleep: { _ in }
        ))
        preEnterFail.setMonitoring(true, for: 201)
        for _ in 0..<50 { await Task.yield() }
        expect(preEnterSends == ["重试"], "TY-08: Pre-Enter nil read must block trailing Enter, got \(preEnterSends)")
        expect(preEnterFail.monitorStates[201]?.retryCount == 0 && preEnterFail.monitorStates[201]?.statusText.contains("失败") == true,
               "TY-08: Cancelled Enter must mark send failed without incrementing retryCount")
        preEnterFail.disableAllMonitoring()

        // TY-09: User starts typing a new draft during the 250ms window before trailing Enter.
        var liveContents = errorText
        var draftRaceSends: [String] = []
        let draftRace = TerminalWatchdogController(dependencies: .init(
            listWindows: { [summary] },
            readTab: { _, _ in
                TerminalTabObservation(windowID: 201, tty: "/dev/ttys013", sessionID: "13:1",
                                       windowName: "codex", isBusy: true,
                                       processes: ["login", "-zsh", "codex"], contents: liveContents)
            },
            sendTabInput: { _, text in draftRaceSends.append(text); return nil },
            syncMonitoredBadges: { _ in }, now: { start },
            sleep: { delay in
                if delay == TerminalHealthAnalyzer.submitEnterDelay {
                    liveContents = "› 用户刚刚输入的新草稿"
                }
            }
        ))
        draftRace.setMonitoring(true, for: 201)
        for _ in 0..<50 { await Task.yield() }
        expect(draftRaceSends == ["重试"], "TY-09: Draft typed during 250ms window must block trailing Enter, got \(draftRaceSends)")
        draftRace.disableAllMonitoring()

        // TY-07: Tab switch or recreated session on same TTY during 1.5s confirm or 250ms Enter window.
        let activeTTY = "/dev/ttys021"
        var activeSession = "200:1"
        var tabRaceSends: [(tty: String, text: String)] = []
        let tabRace = TerminalWatchdogController(dependencies: .init(
            listWindows: { [summary] },
            readTab: { _, expectedTTY in
                if let expectedTTY, expectedTTY != activeTTY { return nil }
                return TerminalTabObservation(windowID: 201, tty: activeTTY, sessionID: activeSession,
                                              windowName: "codex", isBusy: true,
                                              processes: ["login", "-zsh", "codex"], contents: errorText)
            },
            sendTabInput: { target, text in
                guard target.tty == activeTTY && target.sessionID == activeSession else {
                    return "会话已切换"
                }
                tabRaceSends.append((target.tty, text))
                return nil
            },
            syncMonitoredBadges: { _ in }, now: { start },
            sleep: { delay in
                if delay == TerminalHealthAnalyzer.submitEnterDelay {
                    // Simulate tab closed & recreated reusing same TTY with a new login session ID!
                    activeSession = "999:2"
                }
            }
        ))
        tabRace.setMonitoring(true, for: 201)
        for _ in 0..<50 { await Task.yield() }
        expect(tabRaceSends.count == 1 && tabRaceSends[0].text == "重试",
               "TY-07: Recreated session on same TTY during 250ms window must block trailing Enter, got \(tabRaceSends)")
        tabRace.disableAllMonitoring()
    }
}
