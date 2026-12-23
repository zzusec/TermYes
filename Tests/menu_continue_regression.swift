// swiftc Sources/{GridLayout,WindowBadgeController,ContinueSchedule,TerminalManager,GlobalHotKeyController,ScheduledContinueController}.swift Tests/menu_continue_regression.swift -o /tmp/termyes-menu-regression
// This suite compiles Terminal AppleScripts and executes snapshot fixtures against
// in-memory script objects, never the user's Terminal. Agent processes and guard
// management use executables in a temporary HOME, never installed user agents.
import AppKit
import Carbon.HIToolbox
import Foundation

@main
struct MenuContinueRegression {
    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) rethrows {
        if try !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    static func main() async throws {
        scheduleReconfirmation()
        try terminalScripts()
        terminalLayoutSnapshots()
        terminalPollingLifecycle()
        realtimeAlignmentAndBadges()
        terminalResilienceRegressions()
        nativeFullScreenLifecycle()
        shortcutFailures()
        try await scheduledContinue()
        try receiptValidation()
        watchdogTabIdentityIsolation()
        print("Menu continue regression tests passed (Terminal scripts, complete layout snapshots/recovery, activation/hide/new/close lifecycle, shortcuts, schedule persistence/cancellation, dedicated-window receipts & saved replies, explicit schedule reconfirmation/next timer date, fake requests/timeouts, watchdog TTY isolation).")
    }

    @MainActor
    static func scheduleReconfirmation() {
        let confirmations: [(Int, Set<ContinueAgent>)] = [(10, [.claude]), (-10, [.claude]), (10, [.codex])]
        for (offset, agents) in confirmations {
            let suite = "termyes-schedule-reconfirmation.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let calendar = Calendar.current
            let now = Date()
            let current = calendar.dateComponents([.hour, .minute], from: now)
            let future = calendar.dateComponents([.hour, .minute], from: now.addingTimeInterval(TimeInterval(offset * 60)))
            // Near midnight the past choice stays at today's 00:00 instead of wrapping to a future HH:mm.
            let minutes = offset > 0 ? future.hour! * 60 + future.minute! : max(0, current.hour! * 60 + current.minute! + offset)
            let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
            let oldAnchor = calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: yesterday)!
            defaults.set(minutes, forKey: "autoContinueWindowStartMinutes")
            defaults.set(["claude"], forKey: "autoContinueWindowAgents")
            defaults.set(oldAnchor, forKey: "autoContinueWindowAnchorDate")
            let controller = ScheduledContinueController(defaults: defaults, home: FileManager.default.temporaryDirectory.path, manager: nil, openAgentWindows: { _, _, _ in
                expect(false, "Reconfirming or restoring a schedule must not open any agent window")
                return []
            }, closeAgentWindows: {
                expect(false, "Reconfirming or restoring a schedule must not close any window")
            })
            defer { controller.setWindowSchedule(minutes: nil, agents: []) }
            expect(controller.nextContinueDate == nil, "A controller not yet started must not advertise an unscheduled timer")
            let beforeStart = Date()
            controller.start()
            let afterStart = Date()
            expect(defaults.object(forKey: "autoContinueWindowAnchorDate") as? Date == oldAnchor, "Startup must preserve the saved five-hour timeline until explicit confirmation")
            expect(controller.nextContinueDate == ContinueSchedule.nextFire(after: beforeStart, anchor: oldAnchor) || controller.nextContinueDate == ContinueSchedule.nextFire(after: afterStart, anchor: oldAnchor), "Restored cross-day schedules must expose the actual next five-hour boundary, not the original HH:mm")
            expectScheduledTimer(controller)
            let oldTimer = scheduledTimer(controller)!
            let before = Date()
            controller.setWindowSchedule(minutes: minutes, agents: agents)
            let after = Date()
            let anchor = defaults.object(forKey: "autoContinueWindowAnchorDate") as? Date
            expect(anchor != oldAnchor, "Confirming the saved minutes, even with unchanged agents, must replace yesterday's anchor (old: \(oldAnchor), saved: \(String(describing: anchor)))")
            expect(anchor == ContinueSchedule.firstAnchor(minutes: minutes, after: before) || anchor == ContinueSchedule.firstAnchor(minutes: minutes, after: after), "Confirmation must restart at the next occurrence of the freely selected HH:mm")
            expect(!oldTimer.isValid, "Confirmation must cancel the old timeline's timer")
            expect(controller.nextContinueDate == anchor, "The replacement timer must fire at the newly confirmed anchor")
            if offset < 0 {
                expect(!calendar.isDate(anchor!, inSameDayAs: after), "A past HH:mm must start on the next day, not continue yesterday's cycle")
            }
            expect(controller.windowScheduleDescription == String(format: "%02d:%02d", minutes / 60, minutes % 60), "The picker label must show the freely selected HH:mm without implying it repeats daily")
            expectScheduledTimer(controller)
            let restored = ScheduledContinueController(defaults: defaults, home: FileManager.default.temporaryDirectory.path, manager: nil, openAgentWindows: { _, _, _ in
                expect(false, "Restart restoration must only schedule, never open an agent window")
                return []
            }, closeAgentWindows: {
                expect(false, "Restart restoration must only schedule, never close a window")
            })
            defer { restored.setWindowSchedule(minutes: nil, agents: []) }
            restored.start()
            expect(restored.windowStartMinutes == minutes && restored.windowAgents == agents, "A restart must restore the confirmed arbitrary time and agent selection")
            expect(defaults.object(forKey: "autoContinueWindowAnchorDate") as? Date == anchor && restored.nextContinueDate == anchor, "A restart must retain the confirmed timeline without reconfirming the picker")
            expectScheduledTimer(restored)
            let activeTimer = scheduledTimer(controller)!
            controller.setWindowSchedule(minutes: nil, agents: [.claude])
            expect(!activeTimer.isValid && scheduledTimer(controller) == nil && controller.nextContinueDate == nil, "Disabling must invalidate the real timer and clear the advertised next continue date")
            expect(defaults.object(forKey: "autoContinueWindowAnchorDate") == nil && controller.windowScheduleDescription == "关闭", "Disable must remove the persisted anchor and report disabled")
            expect(controller.nextContinueDescription == "未启用", "Disabled menus must not keep showing the previous firing date")
        }
    }

    @MainActor
    static func scheduledTimer(_ controller: ScheduledContinueController) -> Timer? {
        Mirror(reflecting: controller).children.first { $0.label == "windowTimer" }?.value as? Timer
    }

    @MainActor
    static func expectScheduledTimer(_ controller: ScheduledContinueController) {
        guard let date = controller.nextContinueDate else {
            expect(false, "An enabled schedule must expose its next continue date")
            return
        }
        let timer = scheduledTimer(controller)
        expect(timer?.isValid == true && timer?.fireDate == date, "The published next continue date must exactly match the live Timer.fireDate")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = .current
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm z"
        expect(controller.nextContinueDescription.contains(formatter.string(from: date)), "The menu must show the next timer's complete local date, 24-hour time, and timezone: \(controller.nextContinueDescription)")
    }

    @MainActor
    static func terminalScripts() throws {
        var scripts: [String] = []
        var result = NSAppleEventDescriptor(boolean: true)
        var error: NSDictionary?
        var nextContinueWindowID: Int32 = 345
        let manager = TerminalManager(scriptExecutor: { source in
            scripts.append(source)
            var compilationError: NSDictionary?
            expect(NSAppleScript(source: source)!.compileAndReturnError(&compilationError), "Terminal script must compile: \(compilationError?.description ?? source)")
            if source.contains("do script "), error == nil {
                defer { nextContinueWindowID += 1 }
                return (.init(int32: nextContinueWindowID), nil)
            }
            return (result, error)
        })
        expect(manager.openAgentContinueWindows([.claude, .codex], scriptPath: "/a'b/with \"quotes\"/continue_task.py", resultDirectory: "/result's/with \"quotes\"").isEmpty, "Window-start scripts must compile with quoted bundle paths")
        expect(scripts.suffix(2).allSatisfy { $0.contains("do script ") && !$0.contains("every window") && !$0.contains("tabRef") && !$0.contains("in window") && !$0.contains("selected tab") && !$0.contains("return false") && !$0.contains("try") }, "Each continue round must create a dedicated window without inspecting, skipping, or targeting user sessions")
        let scriptsAfterWindows = scripts.count
        manager.closeAgentContinueWindow(.claude)
        expect(scripts.count == scriptsAfterWindows + 1 && scripts.last?.contains("345") == true && scripts.last?.contains("346") == false, "A completed Agent must close its own recorded window immediately")
        let scriptsAfterAgentClose = scripts.count
        manager.closeAgentContinueWindows()
        expect(scripts.count == scriptsAfterAgentClose + 1, "A finished continue round must close any remaining dedicated windows")
        let closeScript = scripts.last ?? ""
        expect(closeScript.contains("exists (first window whose id is currentID)") && closeScript.contains("close (first window whose id is currentID)") && closeScript.contains("346") && !closeScript.contains("345") && !closeScript.contains("front window") && !closeScript.contains("every window"), "Batch cleanup must target only remaining continue window IDs and leave user windows alone")
        let scriptsAfterClose = scripts.count
        manager.closeAgentContinueWindows()
        expect(scripts.count == scriptsAfterClose, "Closing without a recorded continue round must not run a script")
        result = .list()
        result.insert(.init(int32: 12), at: 1)
        result.insert(.null(), at: 2)
        result.insert(.init(int32: -1), at: 3)
        result.insert(.init(int32: 13), at: 4)
        expect(manager.readTerminalWindowIDs() == [12, 13], "Window snapshots must retain live IDs and skip missing or invalid IDs")
        let structuredResult = NSAppleEventDescriptor.list()
        let firstItem = NSAppleEventDescriptor.list()
        firstItem.insert(.init(int32: 12), at: 1)
        firstItem.insert(.init(boolean: true), at: 2)
        firstItem.insert(.init(boolean: false), at: 3)
        let secondItem = NSAppleEventDescriptor.list()
        secondItem.insert(.init(int32: 13), at: 1)
        secondItem.insert(.init(boolean: false), at: 2)
        secondItem.insert(.init(boolean: true), at: 3)
        structuredResult.insert(firstItem, at: 1)
        structuredResult.insert(secondItem, at: 2)
        result = structuredResult
        expect(
            manager.readTerminalWindowStates() == [
                .init(id: 12, visible: true, miniaturized: false),
                .init(id: 13, visible: false, miniaturized: true)
            ],
            "Window snapshots must preserve visibility and miniaturized state for each live window"
        )
        let snapshotScript = scripts.last ?? ""
        expect(snapshotScript.contains("if (count of tabs of currentWindow) > 0 then"), "Window snapshots must exclude closed zero-tab windows")
        expect(snapshotScript.contains("else if visible of currentWindow then") && snapshotScript.contains("set visible of currentWindow to false"), "Already-visible zero-tab windows must be hidden")
        expect(!snapshotScript.contains("close ") && !snapshotScript.contains("do script "), "Window snapshots must never close sessions or create terminals")
        snapshotFixtures(snapshotScript)
        result = .list()
        expect(manager.readTerminalWindowIDs() == [], "An empty snapshot must not reserve any layout slots")
        result = .init(boolean: true)
        expect(manager.applyWindowLayout(windowIDs: [12, 13], frames: [CGRect(x: 0, y: 30, width: 500, height: 800), CGRect(x: 500, y: 30, width: 500, height: 800)]), "Multi-window layout script must compile")
        expect(scripts.last?.contains("try") == false, "Layout must not silently report success after per-window errors")
        expect(scripts.last?.contains("if (count of tabs of currentWindow) > 0 then") == true, "Layout must recheck tabs before showing a window that may have closed after the snapshot")
        expect(scripts.last?.contains("if not (visible of currentWindow) then") == true && scripts.last?.contains("if miniaturized of currentWindow then") == true, "Layout must not unconditionally re-show already-visible windows above frontmost apps")
        expect(scripts.last?.contains("if currentBounds is not desiredBounds then") == true, "Layout must skip set bounds on windows already at their target bounds to avoid spurious SIGWINCH reflows")
        expect(scripts.last?.contains("default settings") == false, "Multi-window layout must never overwrite Terminal default settings")
        expect(manager.applySingleWindowDefaultSize(windowID: 12, within: CGRect(x: 0, y: 30, width: 1200, height: 800), recenter: false), "Single-window default-size script must compile")
        let singleWindowScript = scripts.last ?? ""
        expect(
            singleWindowScript.contains("set defaultCols to number of columns of default settings")
                && singleWindowScript.contains("set defaultRows to number of rows of default settings")
                && !singleWindowScript.contains("set number of columns of default settings")
                && !singleWindowScript.contains("set targetBounds")
                && !singleWindowScript.contains("try"),
            "Single-window handling must read Terminal default settings without mutating them or maximizing to targetBounds"
        )
        singleWindowFixtures(singleWindowScript)
        error = [NSAppleScript.errorNumber: -1743, NSAppleScript.errorMessage: "Not authorized"]
        expect(!manager.applyWindowLayout(windowIDs: [12], frames: [.zero]), "Denied automation must fail layout")
        expect(!manager.automationAuthorized && manager.phase == .needsAutomationPermission, "Permission denial must expose the automation-settings route")
        expect(!manager.openAgentContinueWindows([.claude], scriptPath: "/fake/continue_task.py", resultDirectory: "/fake/results").isEmpty, "Denied window creation must report a failure")
        let scriptsAfterDeniedOpen = scripts.count
        manager.closeAgentContinueWindows()
        expect(scripts.count == scriptsAfterDeniedOpen, "Denied window creation must not leave closable window records")
        error = [NSAppleScript.errorNumber: -10000, NSAppleScript.errorMessage: "Window write failed"]
        expect(!manager.applyWindowLayout(windowIDs: [12], frames: [.zero]), "Layout failures must be returned")
        expect(manager.phase == .error("Terminal 自动化失败：Window write failed"), "Automation failures must retain actual error details")
        error = nil
        result = .init(string: "")
        _ = manager.applyWindowLayout(windowIDs: [12], frames: [.zero])
        expect(manager.automationAuthorized, "A successful automation call must clear the permission-denied flag")
    }

    private static func makeSnapshotDescriptor(_ windows: [TerminalManager.TerminalWindowState]) -> NSAppleEventDescriptor {
        let result = NSAppleEventDescriptor.list()
        for (index, window) in windows.enumerated() {
            let item = NSAppleEventDescriptor.list()
            item.insert(.init(int32: Int32(window.id)), at: 1)
            item.insert(.init(boolean: window.visible), at: 2)
            item.insert(.init(boolean: window.miniaturized), at: 3)
            result.insert(item, at: index + 1)
        }
        return result
    }

    @MainActor
    static func terminalLayoutSnapshots() {
        var liveWindows: [TerminalManager.TerminalWindowState] = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: false)
        ]
        var candidateIDs: Set<Int>? = [12, 13]
        var layouts: [String] = []
        var layoutError: NSDictionary?
        let manager = TerminalManager(scriptExecutor: { source in
            if source.contains("return liveWindowIDs") {
                return (makeSnapshotDescriptor(liveWindows), nil)
            }
            layouts.append(source)
            return (.init(boolean: true), layoutError)
        }, windowServerSnapshot: {
            candidateIDs
        }, visibleFrame: {
            CGRect(x: 0, y: 0, width: 1200, height: 800)
        })

        manager.tileTerminalWindows()
        expect(layouts.count == 1 && manager.terminalWindowCount == 2, "Two live windows must produce a two-window layout")
        let originalLayout = layouts.last

        liveWindows = [.init(id: 12, visible: true, miniaturized: false)]
        for _ in 0..<15 { manager.tileTerminalWindows() }
        expect(layouts.count == 1 && manager.terminalWindowCount == 2, "Even after repeated retries, an incomplete snapshot must preserve the existing two-window layout instead of maximizing one window")

        liveWindows = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 14, visible: true, miniaturized: false)
        ]
        manager.tileTerminalWindows()
        expect(layouts.count == 1, "Matching counts with different window IDs must not pass snapshot validation")

        liveWindows = [
            .init(id: 13, visible: true, miniaturized: false),
            .init(id: 12, visible: true, miniaturized: false)
        ]
        manager.tileTerminalWindows()
        expect(layouts.count == 2 && layouts.last == originalLayout, "Recovery with the same Window Server candidates must restore both windows and preserve their original order")

        // Minimizing window 13 keeps it minimized during passive polling while onscreen window 12 restores to default size.
        liveWindows = [
            .init(id: 13, visible: true, miniaturized: true),
            .init(id: 12, visible: true, miniaturized: false)
        ]
        candidateIDs = [12]
        manager.tileTerminalWindows(force: false, restoreMinimized: false)
        expect(
            layouts.count == 3
                && manager.terminalWindowCount == 1
                && layouts.last?.contains("set targetWindowIDs to {12}") == true
                && layouts.last?.contains("set forceRecenter to true") == true
                && layouts.last?.contains("set targetBounds") == false,
            "Passive polling from 2 windows down to 1 onscreen window must restore default size and recenter instead of maximizing"
        )

        // With zero onscreen windows (e.g. another Space or all windows minimized), passive polling writes nothing.
        candidateIDs = []
        liveWindows = [.init(id: 12, visible: true, miniaturized: false)]
        let layoutsBeforeEmpty = layouts.count
        manager.tileTerminalWindows(force: false, restoreMinimized: false)
        expect(layouts.count == layoutsBeforeEmpty && manager.terminalWindowCount == 0, "Passive polling with zero onscreen candidates must not move offscreen windows")

        // Opening or showing a single window from zero onscreen windows preserves native default size without forcing recenter.
        candidateIDs = [12]
        liveWindows = [.init(id: 12, visible: true, miniaturized: false)]
        manager.tileTerminalWindows()
        expect(
            layouts.count == 4
                && manager.terminalWindowCount == 1
                && layouts.last?.contains("set forceRecenter to false") == true
                && layouts.last?.contains("set targetBounds") == false,
            "A single window opened from zero onscreen windows must keep default Terminal size without maximizing"
        )

        // A genuinely minimized window is restored and included when the canvas is explicitly shown.
        liveWindows = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: true)
        ]
        manager.tileTerminalWindows(force: true, restoreMinimized: true)
        expect(
            layouts.count == 5 && manager.terminalWindowCount == 2 && layouts.last?.contains("set targetWindowIDs to {12, 13}") == true,
            "Explicit show/re-tile must restore minimized Terminal windows into the grid"
        )

        // Ghost / unmapped or other-Space windows (visible=true, miniaturized=false, not onscreen) must never reserve grid slots.
        candidateIDs = [12, 13]
        liveWindows = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: false),
            .init(id: 65, visible: true, miniaturized: false)
        ]
        manager.tileTerminalWindows()
        expect(
            layouts.count == 6 && manager.terminalWindowCount == 2 && layouts.last?.contains("65") == false && layouts.last?.contains("set targetWindowIDs to {12, 13}") == true,
            "Two onscreen windows plus one ghost/other-Space window must still tile across the entire screen"
        )

        candidateIDs = [12, 13, 14]
        liveWindows = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: false),
            .init(id: 14, visible: true, miniaturized: false),
            .init(id: 65, visible: true, miniaturized: false)
        ]
        manager.tileTerminalWindows(force: false, restoreMinimized: false)
        expect(
            layouts.count == 7 && manager.terminalWindowCount == 3 && layouts.last?.contains("65") == false && layouts.last?.contains("set targetWindowIDs to {12, 13, 14}") == true,
            "Three onscreen windows plus one ghost/other-Space window must tile as a full three-window grid"
        )

        // Clockwise hotkey rotation must rotate only the onscreen windows and preserve order across Space switches.
        expect(manager.rotateVisibleOrderClockwise(), "Clockwise rotation must rotate onscreen windows when multiple windows are onscreen")
        manager.tileTerminalWindows()
        expect(
            layouts.count == 8 && layouts.last?.contains("set targetWindowIDs to {14, 12, 13}") == true,
            "Clockwise rotation must ignore ghost/other-Space windows"
        )
        candidateIDs = []
        manager.tileTerminalWindows()
        expect(layouts.count == 8 && manager.terminalWindowCount == 0, "Visiting a Space with no Terminal windows must not move windows on other Spaces")
        candidateIDs = [12, 13, 14]
        manager.tileTerminalWindows()
        expect(
            layouts.count == 9 && layouts.last?.contains("set targetWindowIDs to {14, 12, 13}") == true,
            "Returning from another Space must preserve the rotated onscreen window order"
        )

        candidateIDs = nil
        liveWindows = [.init(id: 12, visible: true, miniaturized: false)]
        manager.tileTerminalWindows()
        expect(layouts.count == 9 && manager.terminalWindowCount == 3, "An unavailable Window Server snapshot must not shrink the layout")

        candidateIDs = []
        liveWindows = []
        manager.tileTerminalWindows()
        expect(layouts.count == 9 && manager.terminalWindowCount == 0, "Closing all windows must clear the count without writing a layout")

        candidateIDs = [12]
        liveWindows = [.init(id: 12, visible: true, miniaturized: false)]
        layoutError = [NSAppleScript.errorNumber: -10000, NSAppleScript.errorMessage: "Window write failed"]
        manager.tileTerminalWindows()
        expect(manager.phase == .error("Terminal 自动化失败：Window write failed"), "Snapshot validation must not hide actual layout write failures")
        layoutError = nil
        manager.tileTerminalWindows()
        expect(manager.phase == .visible && layouts.count == 11, "A failed layout must remain retryable with unchanged window candidates")

        layoutError = [NSAppleScript.errorNumber: -10000, NSAppleScript.errorMessage: "Window write failed again"]
        manager.tileTerminalWindows()
        layoutError = nil
        expect(manager.tileTerminalWindows(force: false) && manager.phase == .visible && layouts.count == 13, "Polling must retry a failed forced layout even when the same windows were previously laid out successfully")
    }

    @MainActor
    static func terminalPollingLifecycle() {
        var liveWindows: [TerminalManager.TerminalWindowState] = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: false)
        ]
        var candidateIDs: Set<Int> = [12, 13]
        var layoutWrites = 0
        var lastWrittenScript = ""
        let manager = TerminalManager(scriptExecutor: { source in
            if source.contains("return liveWindowIDs") {
                return (makeSnapshotDescriptor(liveWindows), nil)
            }
            layoutWrites += 1
            lastWrittenScript = source
            return (.init(boolean: true), nil)
        }, windowServerSnapshot: {
            candidateIDs
        }, visibleFrame: {
            CGRect(x: 0, y: 0, width: 1200, height: 800)
        })

        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 1 && manager.terminalWindowCount == 2, "Activating Terminal normally must start automatic arrangement without the global hotkey")

        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(layoutWrites == 1 && manager.phase == .visible, "Switching focus to Finder or another app must keep Terminal visible behind it without rewriting unchanged bounds")

        manager.pollTerminalWindows(isHidden: true, isActive: false)
        expect(manager.phase == .hidden, "Hiding Terminal must pause its canvas")
        liveWindows = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: false),
            .init(id: 14, visible: true, miniaturized: false)
        ]
        candidateIDs = [12, 13, 14]
        manager.pollTerminalWindows(isHidden: true, isActive: false)
        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(layoutWrites == 1, "Hidden or inactive Terminal must not resume itself or write a layout")

        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 2 && manager.terminalWindowCount == 3 && manager.phase == .visible, "Returning normally and opening a window must resume automatic arrangement")

        liveWindows = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: false)
        ]
        candidateIDs = [12, 13]
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 3 && manager.terminalWindowCount == 2, "Closing a window after returning must automatically align the survivors")

        manager.pollTerminalWindows(isHidden: true, isActive: false)
        liveWindows = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: true)
        ]
        candidateIDs = [12]
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(
            layoutWrites == 4 && manager.terminalWindowCount == 1 && lastWrittenScript.contains("set targetWindowIDs to {12}") && !lastWrittenScript.contains("13"),
            "Returning passively with a minimized window must preserve its minimized state while re-tiling onscreen windows"
        )

        manager.pollTerminalWindows(isHidden: true, isActive: false)
        liveWindows = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: false)
        ]
        candidateIDs = [12, 13, 14]
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 4, "Resuming with an incomplete AppleScript list must wait without enlarging a window")
        liveWindows = [
            .init(id: 12, visible: true, miniaturized: false),
            .init(id: 13, visible: true, miniaturized: false),
            .init(id: 14, visible: true, miniaturized: false)
        ]
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 5 && manager.terminalWindowCount == 3, "The same candidates must be retried after the resumed snapshot becomes complete")
    }

    @MainActor
    static func realtimeAlignmentAndBadges() {
        let liveWindows: [TerminalManager.TerminalWindowState] = [
            .init(id: 21, visible: true, miniaturized: false),
            .init(id: 22, visible: true, miniaturized: false),
            .init(id: 23, visible: true, miniaturized: false)
        ]
        // Screen cocoa visibleFrame (0, 0, 1200, 800) with primaryScreenMaxY 830 -> top-left y in 30...830.
        // 3-window clockwise slots: [0] top-left (0,30,600,400), [1] right (600,30,1200,800), [2] bottom-left (0,430,600,400).
        var screenRect = CGRect(x: 0, y: 0, width: 1200, height: 800)
        var boundsByID: [Int: CGRect] = [
            21: CGRect(x: 0, y: 30, width: 595, height: 388),
            22: CGRect(x: 600, y: 30, width: 595, height: 788),
            23: CGRect(x: 0, y: 430, width: 595, height: 388)
        ]
        var obscuringByID: [Int: [CGRect]] = [:]
        var frontmostWindowID: Int? = 21
        var mouseDown = false
        var layoutWrites = 0
        var lastWrittenScript = ""

        let manager = TerminalManager(
            scriptExecutor: { source in
                if source.contains("return liveWindowIDs") {
                    return (makeSnapshotDescriptor(liveWindows), nil)
                }
                layoutWrites += 1
                lastWrittenScript = source
                return (.init(boolean: true), nil)
            },
            windowServerDetails: {
                .init(
                    candidateIDs: Set(boundsByID.keys),
                    onScreenIDs: Set(boundsByID.keys),
                    boundsByID: boundsByID,
                    obscuringBoundsByID: obscuringByID,
                    frontmostCandidateID: frontmostWindowID
                )
            },
            visibleFrame: { screenRect },
            primaryScreenMaxY: { 830 },
            mouseButtonsPressed: { mouseDown },
            layoutSettleGraceInterval: 0
        )

        // Initial arrangement assigns ①, ②, ③, highlights active window 21 (①) green, and settles without rewriting aligned frames.
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 1 && manager.terminalWindowCount == 3, "Initial three-window grid must write layout once")
        expect(manager.badgeNumber(for: 21) == 1 && manager.badgeNumber(for: 22) == 2 && manager.badgeNumber(for: 23) == 3,
               "Windows 21, 22, 23 must receive permanent badges ①, ②, ③")
        expect(manager.activeBadgePlacements.map(\.label) == ["①", "②", "③"], "All three badges must be visible initially")
        expect(manager.activeBadgePlacements.map(\.isActive) == [true, false, false],
               "Active frontmost Terminal window 21 must show a green active badge ① while others remain inactive")

        // Switching user focus to window 23 turns ③ green; switching to Finder (isActive: false) clears all green highlights.
        frontmostWindowID = 23
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(manager.activeBadgePlacements.map(\.isActive) == [false, false, true],
               "Clicking window 23 must move the green active highlight to badge ③")

        // Subsequent passive polls settle baseline and do not rewrite already-aligned Terminal windows.
        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(manager.activeBadgePlacements.allSatisfy { !$0.isActive },
               "Deactivating Terminal must turn all window badges back to inactive state")
        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(layoutWrites == 1 && manager.isLayoutAligned, "Settled character-snapped Terminal windows must report aligned without redundant rewrites")

        // Scroller style change / font zoom shrinks widths by 18pt without changing window IDs -> real-time detector heals!
        boundsByID[21] = CGRect(x: 0, y: 30, width: 577, height: 388)
        boundsByID[22] = CGRect(x: 600, y: 30, width: 577, height: 788)
        boundsByID[23] = CGRect(x: 0, y: 430, width: 577, height: 388)
        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(layoutWrites == 2, "Shrinkage of existing windows must automatically trigger re-tiling even when window IDs are unchanged")
        // Simulate Terminal expanding back to fill slots after re-tile.
        boundsByID[21] = CGRect(x: 0, y: 30, width: 596, height: 388)
        boundsByID[22] = CGRect(x: 600, y: 30, width: 596, height: 788)
        boundsByID[23] = CGRect(x: 0, y: 430, width: 596, height: 388)
        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(layoutWrites == 2 && manager.isLayoutAligned, "Re-expanded windows must lock new settled baseline and report aligned")

        // Dragging a window while mouse button is held must NOT fight the user's cursor; badge follows dragged window.
        mouseDown = true
        boundsByID[21] = CGRect(x: 85, y: 70, width: 596, height: 388)
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 2 && !manager.isLayoutAligned, "While mouse button is pressed, drift is detected without fighting the drag")
        expect(manager.activeBadgePlacements.first(where: { $0.windowID == 21 })?.topLeftFrame.minX == 653,
               "Badge ① must follow dragged window 21 in real time")

        // Releasing mouse button snaps window 21 back into its grid slot.
        mouseDown = false
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 3, "Releasing mouse after dragging a tiled window must snap it back to the grid")
        boundsByID[21] = CGRect(x: 0, y: 30, width: 596, height: 388)
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(manager.isLayoutAligned && layoutWrites == 3, "Snapped window must return to aligned state")

        // Dock height or display scaling changes visibleFrame -> real-time detector re-tiles automatically.
        screenRect = CGRect(x: 0, y: 0, width: 1440, height: 820)
        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(layoutWrites == 4 && lastWrittenScript.contains("720"), "Screen/Dock visibleFrame change must re-tile to new dimensions")
        boundsByID[21] = CGRect(x: 0, y: 10, width: 716, height: 398)
        boundsByID[22] = CGRect(x: 720, y: 10, width: 716, height: 808)
        boundsByID[23] = CGRect(x: 0, y: 420, width: 716, height: 398)
        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(manager.isLayoutAligned && layoutWrites == 4, "Updated screen layout must settle cleanly")

        // Physical minimum width convergence: if huge font prevents shrinking below 800pt, stop retrying after 2 unchanged attempts.
        boundsByID[21] = CGRect(x: 0, y: 10, width: 800, height: 398)
        manager.pollTerminalWindows(isHidden: false, isActive: false) // attempt 1 -> writes 5
        manager.pollTerminalWindows(isHidden: false, isActive: false) // attempt 2 -> writes 6
        manager.pollTerminalWindows(isHidden: false, isActive: false) // converges -> no write!
        manager.pollTerminalWindows(isHidden: false, isActive: false) // remains converged!
        expect(layoutWrites == 6 && manager.isLayoutAligned, "Unchangeable physical window limits must converge instead of looping")

        // Clockwise rotation moves positions (23 -> top-left, 21 -> right, 22 -> bottom-left) while keeping ①, ②, ③ unchanged!
        expect(manager.rotateVisibleOrderClockwise(), "Clockwise rotation must succeed for 3 windows")
        manager.tileTerminalWindows()
        boundsByID[23] = CGRect(x: 0, y: 10, width: 716, height: 398)
        boundsByID[21] = CGRect(x: 720, y: 10, width: 716, height: 808)
        boundsByID[22] = CGRect(x: 0, y: 420, width: 716, height: 398)
        manager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(manager.badgeNumber(for: 21) == 1 && manager.badgeNumber(for: 22) == 2 && manager.badgeNumber(for: 23) == 3,
               "Clockwise rotation must never alter window badge numbers")
        let placements = manager.activeBadgePlacements
        expect(placements.map(\.label) == ["③", "①", "②"], "Rotated slots must display ③ at top-left, ① at right, ② at bottom-left")
        expect(placements[1].windowID == 21 && placements[1].topLeftFrame.minX > 1400, "Badge ① must travel with window 21 to the right column")

        // Covering window 21's corner with Finder hides ① without hiding ③ or ②.
        obscuringByID = [21: [CGRect(x: 1200, y: 0, width: 240, height: 300)]]
        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(manager.activeBadgePlacements.map(\.label) == ["③", "②"], "Finder covering window 21's corner must hide ①")
        obscuringByID = [:]
        manager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(manager.activeBadgePlacements.map(\.label) == ["③", "①", "②"], "Uncovering window 21 must restore ①")

        // Hiding Terminal clears visible badges while preserving badge assignments on return.
        manager.pollTerminalWindows(isHidden: true, isActive: false)
        expect(manager.activeBadgePlacements.isEmpty, "Hiding Terminal must hide all floating badges")
        expect(manager.badgeNumber(for: 21) == 1 && manager.badgeNumber(for: 23) == 3, "Hiding must preserve badge identity")

        // Verify character-cell snap packing inside applyWindowLayout closes inter-column and inter-row remainder seams.
        var packScripts: [String] = []
        let packManager = TerminalManager(scriptExecutor: { source in
            packScripts.append(source)
            let list = NSAppleEventDescriptor.list()
            // Simulate Terminal snapping 3 windows with 4pt horizontal and 12pt vertical cell remainders on first pass.
            let rows: [[Int32]] = packScripts.count == 1
                ? [[0, 33, 731, 440], [735, 33, 1466, 856], [0, 451, 731, 858]]
                : [[4, 33, 735, 440], [735, 33, 1466, 856], [4, 440, 735, 847]]
            for (index, rect) in rows.enumerated() {
                let item = NSAppleEventDescriptor.list()
                for (sub, value) in rect.enumerated() {
                    item.insert(.init(int32: value), at: sub + 1)
                }
                list.insert(item, at: index + 1)
            }
            return (list, nil)
        })
        let slots = [
            CGRect(x: 0, y: 33, width: 735, height: 418),
            CGRect(x: 735, y: 33, width: 735, height: 837),
            CGRect(x: 0, y: 451, width: 735, height: 419)
        ]
        expect(packManager.applyWindowLayout(windowIDs: [21, 22, 23], frames: slots, within: CGRect(x: 0, y: 33, width: 1470, height: 837)),
               "Snap-packed layout must succeed")
        expect(packScripts.count == 2 && packScripts[1].contains("{4, 33, 735, 440}, {735, 33, 1466, 856}, {4, 440, 735, 847}"),
               "Second pass must pack snapped Terminal windows edge-to-edge with zero vertical and horizontal seams")
    }

    @MainActor
    static func terminalResilienceRegressions() {
        // 1. Transient NSRunningApplication lookup blip during app-switch (SETFRONT) while PID is alive
        // must preserve badges, alignment baseline, and self-healing without requiring manual re-tile;
        // genuine process exit followed by relaunch must clear candidate cache and re-tile cleanly.
        let liveWindows: [TerminalManager.TerminalWindowState] = [
            .init(id: 21, visible: true, miniaturized: false),
            .init(id: 22, visible: true, miniaturized: false)
        ]
        var boundsByID: [Int: CGRect] = [
            21: CGRect(x: 0, y: 30, width: 598, height: 790),
            22: CGRect(x: 600, y: 30, width: 598, height: 790)
        ]
        var processState: (pid: pid_t, isHidden: Bool, isActive: Bool)? = (736, false, true)
        var kernelAlive = true
        var scriptCalls = 0
        var layoutWrites = 0

        let processManager = TerminalManager(
            scriptExecutor: { source in
                scriptCalls += 1
                if source.contains("return liveWindowIDs") {
                    return (makeSnapshotDescriptor(liveWindows), nil)
                }
                layoutWrites += 1
                return (.init(boolean: true), nil)
            },
            windowServerDetails: {
                .init(
                    candidateIDs: Set(boundsByID.keys),
                    onScreenIDs: Set(boundsByID.keys),
                    boundsByID: boundsByID,
                    frontmostCandidateID: 21
                )
            },
            visibleFrame: { CGRect(x: 0, y: 0, width: 1200, height: 800) },
            primaryScreenMaxY: { 830 },
            mouseButtonsPressed: { false },
            terminalProcessSnapshot: { processState },
            processAlive: { _ in kernelAlive },
            layoutSettleGraceInterval: 0
        )

        processManager.pollTerminalState()
        processManager.pollTerminalState() // settle baseline
        expect(layoutWrites == 1 && processManager.phase == .visible, "Initial active Terminal state must tile once")
        expect(processManager.badgeNumber(for: 21) == 1 && processManager.badgeNumber(for: 22) == 2,
               "Initial windows must hold permanent badges ① and ②")

        // Simulate LaunchServices SETFRONT transiently returning nil while Terminal PID 736 is still alive.
        processState = nil
        kernelAlive = true
        processManager.pollTerminalState()
        expect(processManager.phase == .visible && processManager.terminalWindowCount == 2,
               "Transient LaunchServices miss for a live PID must not mark Terminal as stopped")
        expect(processManager.badgeNumber(for: 21) == 1 && processManager.badgeNumber(for: 22) == 2,
               "Transient LaunchServices miss must not wipe window badge assignments")

        // Resume normal process visibility and zoom window 21 full-screen (204x52 symptom): must auto-heal immediately!
        processState = (736, false, true)
        boundsByID[21] = CGRect(x: 0, y: 30, width: 1200, height: 800)
        processManager.pollTerminalState()
        expect(layoutWrites == 2, "After a transient app-switch blip, zoomed/drifted windows must still self-heal automatically")
        boundsByID[21] = CGRect(x: 0, y: 30, width: 598, height: 790)
        processManager.pollTerminalState()
        expect(processManager.isLayoutAligned, "Healed window must settle back to aligned state")

        // Simulate genuine Terminal termination and relaunch with same candidate IDs.
        processState = nil
        kernelAlive = false
        processManager.pollTerminalState()
        expect(processManager.phase == .terminalNotRunning && processManager.terminalWindowCount == 0,
               "True Terminal termination must transition to terminalNotRunning")
        processState = (999, false, true)
        kernelAlive = true
        processManager.pollTerminalState()
        expect(processManager.phase == .visible && processManager.terminalWindowCount == 2 && layoutWrites == 3,
               "Relaunched Terminal must re-tile immediately instead of getting stuck on stale candidate IDs")

        // 2. Scheduled follow-up passes must not re-bounce windows via AppleScript when already aligned,
        // and persistent non-tab windows (alert sheets, Settings, Inspector) must quiesce after bounded retries.
        let callsBeforeReconcile = scriptCalls
        processManager.reconcileScheduledTilePass(restoreMinimized: false)
        expect(scriptCalls == callsBeforeReconcile,
               "Follow-up scheduled pass must send zero AppleEvents when WindowServer bounds already match expected layout")

        // Add onscreen close-confirmation sheet / Settings window 9999 absent from AppleScript tab windows.
        boundsByID[9999] = CGRect(x: 360, y: 200, width: 420, height: 220)
        let writesBeforeSheet = layoutWrites
        for _ in 0..<3 {
            processManager.pollTerminalState()
        }
        let callsAfterBoundedRetries = scriptCalls
        for _ in 0..<10 {
            processManager.pollTerminalState()
        }
        expect(layoutWrites == writesBeforeSheet,
               "Onscreen close-confirmation sheet must never shrink or rewrite existing tiled windows")
        expect(scriptCalls == callsAfterBoundedRetries,
               "Persistent non-tab dialog windows must stop triggering AppleScript snapshots after bounded retries")

        // Dismissing sheet 9999 and closing window 22 must immediately resume normal layout updates.
        boundsByID.removeValue(forKey: 9999)
        processManager.pollTerminalState()
        expect(layoutWrites == writesBeforeSheet, "Dismissing a sheet with unchanged terminal windows must not rewrite bounds")

        // 3. Physical cell-limit convergence with shifted origin must not flip-flop isLayoutAligned on later polls.
        var originShiftedBounds: [Int: CGRect] = [
            21: CGRect(x: 12, y: 38, width: 620, height: 790),
            22: CGRect(x: 632, y: 38, width: 568, height: 790)
        ]
        var alignmentTransitions = 0
        let convergenceManager = TerminalManager(
            scriptExecutor: { source in
                if source.contains("return liveWindowIDs") {
                    return (makeSnapshotDescriptor(liveWindows), nil)
                }
                return (.init(boolean: true), nil)
            },
            windowServerDetails: {
                .init(
                    candidateIDs: [21, 22],
                    onScreenIDs: [21, 22],
                    boundsByID: originShiftedBounds,
                    frontmostCandidateID: 21
                )
            },
            visibleFrame: { CGRect(x: 0, y: 0, width: 1200, height: 800) },
            primaryScreenMaxY: { 830 },
            mouseButtonsPressed: { false },
            layoutSettleGraceInterval: 0
        )
        let cancellable = convergenceManager.$isLayoutAligned.dropFirst().sink { _ in
            alignmentTransitions += 1
        }
        defer { cancellable.cancel() }
        convergenceManager.pollTerminalWindows(isHidden: false, isActive: true)
        for _ in 0..<4 {
            convergenceManager.pollTerminalWindows(isHidden: false, isActive: false)
        }
        expect(convergenceManager.isLayoutAligned, "Origin-shifted physical limit must converge to aligned")
        let transitionsAfterConvergence = alignmentTransitions
        for _ in 0..<6 {
            convergenceManager.pollTerminalWindows(isHidden: false, isActive: false)
        }
        expect(alignmentTransitions == transitionsAfterConvergence,
               "Converged origin-shifted windows must not flip-flop @Published isLayoutAligned on every poll")
        originShiftedBounds[21] = CGRect(x: 80, y: 90, width: 620, height: 790)
        convergenceManager.pollTerminalWindows(isHidden: false, isActive: false)
        expect(alignmentTransitions > transitionsAfterConvergence, "Real subsequent drift must still be detected")

        // 4. Vertical jitter regressions:
        //    (a) Upward-snapped 2x2 rows must clamp flush above Dock without a Pass-2 bounce to y=455..878;
        //    (b) Position-only drift heals in one direct packed pass without bouncing lower rows to unpacked slots;
        //    (c) No-op screen notifications and brief transient Dock height oscillations emit zero retiles,
        //        while a sustained Dock change retiles exactly once after debounce.
        func makeBoundsDescriptor(_ rects: [CGRect]) -> NSAppleEventDescriptor {
            let list = NSAppleEventDescriptor.list()
            for (index, rect) in rects.enumerated() {
                let item = NSAppleEventDescriptor.list()
                item.insert(.init(int32: Int32(rect.minX.rounded())), at: 1)
                item.insert(.init(int32: Int32(rect.minY.rounded())), at: 2)
                item.insert(.init(int32: Int32(rect.maxX.rounded())), at: 3)
                item.insert(.init(int32: Int32(rect.maxY.rounded())), at: 4)
                list.insert(item, at: index + 1)
            }
            return list
        }

        let fourLive: [TerminalManager.TerminalWindowState] = [31, 32, 33, 34].map {
            .init(id: $0, visible: true, miniaturized: false)
        }
        let dockClampedBounds: [Int: CGRect] = [
            31: CGRect(x: 0, y: 33, width: 735, height: 422),
            32: CGRect(x: 735, y: 33, width: 735, height: 422),
            33: CGRect(x: 735, y: 451, width: 735, height: 423),
            34: CGRect(x: 0, y: 451, width: 735, height: 423)
        ]
        var dockWriteScripts: [String] = []
        let dockManager = TerminalManager(
            scriptExecutor: { source in
                if source.contains("return liveWindowIDs") {
                    return (makeSnapshotDescriptor(fourLive), nil)
                }
                dockWriteScripts.append(source)
                return (makeBoundsDescriptor([
                    dockClampedBounds[31]!,
                    dockClampedBounds[32]!,
                    dockClampedBounds[33]!,
                    dockClampedBounds[34]!
                ]), nil)
            },
            windowServerDetails: {
                .init(
                    candidateIDs: [31, 32, 33, 34],
                    onScreenIDs: [31, 32, 33, 34],
                    boundsByID: dockClampedBounds,
                    frontmostCandidateID: 31
                )
            },
            visibleFrame: { CGRect(x: 0, y: 82, width: 1470, height: 841) },
            primaryScreenMaxY: { 956 },
            mouseButtonsPressed: { false },
            layoutSettleGraceInterval: 0
        )
        dockManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(dockWriteScripts.count == 1,
               "Upward-snapped 2x2 windows already clamped at y=451..874 must not trigger a second Dock-overflowing pack pass")
        expect(!dockWriteScripts[0].contains("878"),
               "Layout script must never push bottom-row Terminal windows past Dock top (874)")
        for _ in 0..<5 {
            dockManager.pollTerminalWindows(isHidden: false, isActive: true)
        }
        expect(dockWriteScripts.count == 1 && dockManager.isLayoutAligned,
               "Dock-clamped 2x2 layout must settle immediately with zero vertical ping-pong writes")

        // Position-only drift with downward-snapped packed rows must heal in 1 single direct write (no slot->pack bounce).
        var packedNow = Date(timeIntervalSince1970: 1_700_001_000)
        var packedScreen = CGRect(x: 0, y: 82, width: 1470, height: 841)
        let packedBaseline: [Int: CGRect] = [
            31: CGRect(x: 5, y: 33, width: 730, height: 407),
            32: CGRect(x: 735, y: 33, width: 730, height: 407),
            33: CGRect(x: 735, y: 440, width: 730, height: 407),
            34: CGRect(x: 5, y: 440, width: 730, height: 407)
        ]
        var packedBounds = packedBaseline
        var packedScripts: [String] = []
        let jitterManager = TerminalManager(
            scriptExecutor: { source in
                if source.contains("return liveWindowIDs") {
                    return (makeSnapshotDescriptor(fourLive), nil)
                }
                packedScripts.append(source)
                if source.contains("{0, 453, 735, 874}") {
                    // Simulate Pass 1 snapping downward to 730x407 at slot origins (453 for bottom row).
                    return (makeBoundsDescriptor([
                        CGRect(x: 0, y: 33, width: 730, height: 407),
                        CGRect(x: 735, y: 33, width: 730, height: 407),
                        CGRect(x: 735, y: 453, width: 730, height: 407),
                        CGRect(x: 0, y: 453, width: 730, height: 407)
                    ]), nil)
                }
                // Direct packed write returns packed positions without touching lower-row y=440.
                return (makeBoundsDescriptor([
                    packedBaseline[31]!,
                    packedBaseline[32]!,
                    packedBaseline[33]!,
                    packedBaseline[34]!
                ]), nil)
            },
            windowServerDetails: {
                .init(
                    candidateIDs: [31, 32, 33, 34],
                    onScreenIDs: [31, 32, 33, 34],
                    boundsByID: packedBounds,
                    frontmostCandidateID: 31
                )
            },
            visibleFrame: { packedScreen },
            primaryScreenMaxY: { 956 },
            mouseButtonsPressed: { false },
            nowProvider: { packedNow },
            layoutSettleGraceInterval: 0,
            screenChangeDebounceInterval: 0.35
        )
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(packedScripts.count == 2, "Initial downward-snapped 2x2 layout should perform slot + pack passes")
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(jitterManager.isLayoutAligned && packedScripts.count == 2, "Initial packed 2x2 layout must settle cleanly")

        // Nudge window 31 position only (size unchanged) -> must heal in 1 single direct packed pass (never bouncing row 2 to y=453).
        packedBounds[31] = CGRect(x: 45, y: 63, width: 730, height: 407)
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(packedScripts.count == 3, "Position-only drift must heal in a single AppleScript write instead of a two-pass slot+pack bounce")
        expect(packedScripts[2].contains("{5, 440, 735, 847}") && !packedScripts[2].contains("{0, 453,"),
               "Direct position healing must target packed y=440 rather than bouncing lower windows back to unpacked slot y=453")
        packedBounds = packedBaseline
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(jitterManager.isLayoutAligned && packedScripts.count == 3, "Direct position heal must return to settled state")

        // No-op screen parameter notification (True Tone / HDR / unrelated display event) must emit zero retiles.
        jitterManager.noteScreenParametersChanged()
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(packedScripts.count == 3, "Unchanged visibleFrame after screen parameter notification must not force a retile")

        // Transient Dock height oscillation (841 -> 843 -> 841 within 0.35s debounce) must emit zero retiles.
        packedNow = packedNow.addingTimeInterval(0.10)
        packedScreen = CGRect(x: 0, y: 80, width: 1470, height: 843)
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        packedNow = packedNow.addingTimeInterval(0.15)
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        packedNow = packedNow.addingTimeInterval(0.10)
        packedScreen = CGRect(x: 0, y: 82, width: 1470, height: 841)
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(packedScripts.count == 3, "Brief transient Dock height blip must be absorbed by screen-change debounce with zero retiles")

        // Sustained Dock height change held past 0.35s must retile once cleanly to the new visibleFrame.
        packedNow = packedNow.addingTimeInterval(0.20)
        packedScreen = CGRect(x: 0, y: 78, width: 1470, height: 845)
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(packedScripts.count == 3, "New visibleFrame must wait for debounce interval before retiling")
        packedNow = packedNow.addingTimeInterval(0.40)
        jitterManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(packedScripts.count == 4 && packedScripts[3].contains("878"),
               "Sustained visibleFrame change after debounce must retile to the updated screen bounds")
    }

    @MainActor
    static func nativeFullScreenLifecycle() {
        // 1. Pure display geometry classification across notch MacBooks, external monitors, Split View, and Desktop zoom.
        let notchDesktop = TerminalManager.DisplayGeometry(
            fullFrame: CGRect(x: 0, y: 0, width: 1470, height: 956),
            visibleFrame: CGRect(x: 0, y: 33, width: 1470, height: 837),
            safeTopInset: 32
        )
        let notchDockHiddenDesktop = TerminalManager.DisplayGeometry(
            fullFrame: CGRect(x: 0, y: 0, width: 1470, height: 956),
            visibleFrame: CGRect(x: 0, y: 33, width: 1470, height: 919),
            safeTopInset: 32
        )
        let notchFullScreenSpace = TerminalManager.DisplayGeometry(
            fullFrame: CGRect(x: 0, y: 0, width: 1470, height: 956),
            visibleFrame: CGRect(x: 0, y: 32, width: 1470, height: 924),
            safeTopInset: 32
        )
        expect(
            TerminalManager.detectFullScreenWindowIDs(
                candidateIDs: [11556],
                boundsByID: [11556: CGRect(x: 0, y: 0, width: 1470, height: 956)],
                displays: [notchFullScreenSpace]
            ) == [11556],
            "Full-display Terminal window in Full Screen Space must be detected as native fullscreen"
        )
        expect(
            TerminalManager.detectFullScreenWindowIDs(
                candidateIDs: [11556],
                boundsByID: [11556: CGRect(x: 0, y: 33, width: 1470, height: 923)],
                displays: [notchFullScreenSpace]
            ) == [11556],
            "Notch-bezel-inset fullscreen Terminal window in Full Screen Space must be detected as native fullscreen"
        )
        expect(
            TerminalManager.detectFullScreenWindowIDs(
                candidateIDs: [11556],
                boundsByID: [11556: CGRect(x: 0, y: 58, width: 1470, height: 898)],
                displays: [notchFullScreenSpace],
                previouslyFullScreenIDs: [11556]
            ) == [11556],
            "Hovering top menu bar / toolbar inside Full Screen Space must retain fullscreen classification"
        )
        expect(
            TerminalManager.detectFullScreenWindowIDs(
                candidateIDs: [11556],
                boundsByID: [11556: CGRect(x: 0, y: 33, width: 1470, height: 837)],
                displays: [notchDesktop]
            ).isEmpty,
            "Desktop zoomed window above Dock must never be mistaken for native fullscreen"
        )
        expect(
            TerminalManager.detectFullScreenWindowIDs(
                candidateIDs: [11556],
                boundsByID: [11556: CGRect(x: 0, y: 33, width: 1470, height: 919)],
                displays: [notchDockHiddenDesktop]
            ).isEmpty,
            "Desktop zoomed window with Dock auto-hide strip must never be mistaken for native fullscreen"
        )
        expect(
            TerminalManager.detectFullScreenWindowIDs(
                candidateIDs: [21, 22],
                boundsByID: [
                    21: CGRect(x: 0, y: 0, width: 1470, height: 956),
                    22: CGRect(x: 735, y: 33, width: 735, height: 837)
                ],
                displays: [notchFullScreenSpace]
            ).isEmpty,
            "Overlapping windows on the same Space live on Desktop and must never be classified as native fullscreen"
        )

        let externalFullScreenSpace = TerminalManager.DisplayGeometry(
            fullFrame: CGRect(x: 1470, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1470, y: 0, width: 1920, height: 1080),
            safeTopInset: 0
        )
        expect(
            TerminalManager.detectFullScreenWindowIDs(
                candidateIDs: [31],
                boundsByID: [31: CGRect(x: 1470, y: 0, width: 955, height: 1080)],
                displays: [externalFullScreenSpace]
            ) == [31],
            "Split View Full Screen Terminal paired with another app must be preserved without resizing"
        )
        expect(
            TerminalManager.detectFullScreenWindowIDs(
                candidateIDs: [31, 32],
                boundsByID: [
                    31: CGRect(x: 1470, y: 0, width: 955, height: 1080),
                    32: CGRect(x: 2435, y: 0, width: 955, height: 1080)
                ],
                displays: [externalFullScreenSpace]
            ) == [31, 32],
            "Two Terminal windows in Split View Full Screen separated by macOS divider must both be preserved"
        )

        // 2. End-to-end 6-window -> Window ⑤ Full Screen (mid-animation + settled + menu bar hover) -> exit Full Screen.
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var liveWindows: [TerminalManager.TerminalWindowState] = (11...16).map {
            .init(id: $0, visible: true, miniaturized: false)
        }
        var screenVisible = CGRect(x: 0, y: 86, width: 1470, height: 837)
        let desktopBounds: [Int: CGRect] = [
            11: CGRect(x: 0, y: 33, width: 490, height: 418),
            12: CGRect(x: 490, y: 33, width: 490, height: 418),
            13: CGRect(x: 980, y: 33, width: 490, height: 418),
            14: CGRect(x: 980, y: 451, width: 490, height: 419),
            15: CGRect(x: 490, y: 451, width: 490, height: 419),
            16: CGRect(x: 0, y: 451, width: 490, height: 419)
        ]
        var boundsByID = desktopBounds
        var fullScreenIDs: Set<Int> = []
        let frontmostID: Int? = 15
        var layoutWrites = 0
        var writtenScripts: [String] = []

        let fsManager = TerminalManager(
            scriptExecutor: { source in
                if source.contains("return liveWindowIDs") {
                    return (makeSnapshotDescriptor(liveWindows), nil)
                }
                layoutWrites += 1
                writtenScripts.append(source)
                return (.init(boolean: true), nil)
            },
            windowServerDetails: {
                .init(
                    candidateIDs: Set(boundsByID.keys),
                    onScreenIDs: Set(boundsByID.keys),
                    fullScreenIDs: fullScreenIDs,
                    boundsByID: boundsByID,
                    frontmostCandidateID: frontmostID
                )
            },
            visibleFrame: { screenVisible },
            fullDisplayFrame: { CGRect(x: 0, y: 0, width: 1470, height: 956) },
            primaryScreenMaxY: { 956 },
            mouseButtonsPressed: { false },
            nowProvider: { now },
            layoutSettleGraceInterval: 0,
            spaceTransitionGraceInterval: 0.70
        )

        fsManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 1 && fsManager.terminalWindowCount == 6, "Initial 6-window desktop wall must tile once")
        expect(fsManager.badgeNumber(for: 15) == 5 && fsManager.activeBadgePlacements.count == 6,
               "Window 15 must hold permanent badge ⑤ on the 6-window wall")

        // User clicks green Full Screen button on window 15 (⑤): Space switches immediately while bounds are mid-animation!
        now = now.addingTimeInterval(0.20)
        boundsByID = [15: CGRect(x: 180, y: 120, width: 1100, height: 720)]
        fullScreenIDs = []
        fsManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(
            layoutWrites == 1,
            "Mid-animation entry into Full Screen Space must not fire applySingleWindowDefaultSize 120x30 shrinkage"
        )
        expect(fsManager.activeBadgePlacements.isEmpty, "Desktop badges must clear as soon as the Space switches")

        // Still mid-animation at +0.35s: remains suppressed during Space transition grace window.
        now = now.addingTimeInterval(0.15)
        boundsByID = [15: CGRect(x: 40, y: 20, width: 1390, height: 910)]
        fsManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 1, "Space transition grace window must suppress layout writes until fullscreen settles")

        // Full Screen settles at +0.80s: window 15 covers (0, 0, 1470, 956) and Dock/MenuBar vanish from visibleFrame.
        now = now.addingTimeInterval(0.65)
        boundsByID = [15: CGRect(x: 0, y: 0, width: 1470, height: 956)]
        fullScreenIDs = [15]
        screenVisible = CGRect(x: 0, y: 0, width: 1470, height: 956)
        fsManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(
            layoutWrites == 1 && fsManager.terminalWindowCount == 0 && fsManager.activeBadgePlacements.isEmpty,
            "Settled native fullscreen window must never be shrunk to 120x30 or covered by a titlebar badge"
        )
        expect(fsManager.badgeNumber(for: 15) == 5, "Permanent badge identity ⑤ must remain preserved while fullscreen")

        // Hovering top of screen in Full Screen slides Menu Bar down (changing visibleFrame) -> still zero writes!
        now = now.addingTimeInterval(1.0)
        screenVisible = CGRect(x: 0, y: 0, width: 1470, height: 923)
        fsManager.noteEnvironmentGeometryChanged()
        fsManager.pollTerminalWindows(isHidden: false, isActive: true)
        fsManager.reconcileScheduledTilePass(restoreMinimized: false)
        expect(layoutWrites == 1, "Menu bar slide-down and follow-up passes inside Full Screen must emit zero AppleScripts")

        // Single-window fullscreen case (all other windows closed while 15 stays in Full Screen): still untouched!
        liveWindows = [.init(id: 15, visible: true, miniaturized: false)]
        now = now.addingTimeInterval(1.0)
        fsManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(layoutWrites == 1, "A sole Terminal window in native Full Screen must also remain untouched")

        // Restore all 6 windows and exit Full Screen back to Desktop Space -> all 6 windows re-tile cleanly with ①..⑥!
        liveWindows = (11...16).map { .init(id: $0, visible: true, miniaturized: false) }
        now = now.addingTimeInterval(1.0)
        screenVisible = CGRect(x: 0, y: 86, width: 1470, height: 837)
        boundsByID = desktopBounds
        fullScreenIDs = []
        fsManager.pollTerminalWindows(isHidden: false, isActive: true)
        expect(
            layoutWrites == 2 && fsManager.terminalWindowCount == 6 && fsManager.badgeNumber(for: 15) == 5,
            "Exiting Full Screen back to Desktop Space must re-tile all 6 windows and preserve badge ⑤"
        )
        expect(writtenScripts.last?.contains("defaultCols") == false, "Returning to 6-window wall must run multi-window grid layout")
    }

    @MainActor
    static func snapshotFixtures(_ source: String) {
        let fixture = """
        script firstLiveWindow
            property fixtureID : 12
            property fixtureTabs : {1}
            property fixtureVisible : true
            property fixtureMiniaturized : false
        end script
        script closedWindow
            property fixtureID : 13
            property fixtureTabs : {}
            property fixtureVisible : true
            property fixtureMiniaturized : false
        end script
        script lastLiveWindow
            property fixtureID : 14
            property fixtureTabs : {1}
            property fixtureVisible : false
            property fixtureMiniaturized : true
        end script
        script pendingWindow
            property fixtureID : missing value
        end script
        script invalidIDWindow
            property fixtureID : -1
        end script
        script nonnumericIDWindow
            property fixtureID : "not a window ID"
        end script
        script windowSource
            property fixtureWindows : {}
        end script
        set fixtureWindows of windowSource to {missing value, firstLiveWindow, pendingWindow, closedWindow, invalidIDWindow, nonnumericIDWindow, missing value, lastLiveWindow}
        """
        // Alias Terminal dictionary terms so the same loop runs on local script properties.
        let snapshot = source.replacingOccurrences(of: "tell application id \"com.apple.Terminal\"", with: "tell windowSource")
            .replacingOccurrences(of: "in windows", with: "in (fixtureWindows of windowSource)")
            .replacingOccurrences(of: "id of currentWindow", with: "fixtureID of currentWindow")
            .replacingOccurrences(of: "tabs of currentWindow", with: "fixtureTabs of currentWindow")
            .replacingOccurrences(of: "visible of currentWindow", with: "fixtureVisible of currentWindow")
            .replacingOccurrences(of: "miniaturized of currentWindow", with: "fixtureMiniaturized of currentWindow")
            .replacingOccurrences(of: "return liveWindowIDs", with: "return {liveWindowIDs, fixtureVisible of closedWindow}")
        var error: NSDictionary?
        let result = NSAppleScript(source: fixture + "\n" + snapshot)!.executeAndReturnError(&error)
        expect(error == nil, "Stale window references must not abort a snapshot: \(error?.description ?? "")")
        let states = result.atIndex(1)
        expect(
            states?.numberOfItems == 2
                && states?.atIndex(1)?.atIndex(1)?.int32Value == 12
                && states?.atIndex(1)?.atIndex(2)?.booleanValue == true
                && states?.atIndex(1)?.atIndex(3)?.booleanValue == false
                && states?.atIndex(2)?.atIndex(1)?.int32Value == 14
                && states?.atIndex(2)?.atIndex(2)?.booleanValue == false
                && states?.atIndex(2)?.atIndex(3)?.booleanValue == true,
            "Snapshots must preserve live windows and states before and after stale, pending, nonnumeric, negative-ID and zero-tab windows"
        )
        expect(result.atIndex(2)?.booleanValue == false, "Snapshots must still hide zero-tab frames without closing live sessions")

        let indexRaceSnapshot = snapshot.replacingOccurrences(
            of: "set currentID to fixtureID of currentWindow",
            with: "if currentWindow is closedWindow then error \"Invalid index\" number -1719\nset currentID to fixtureID of currentWindow"
        )
        error = nil
        let indexRaceResult = NSAppleScript(source: fixture + "\n" + indexRaceSnapshot)!.executeAndReturnError(&error)
        expect(error == nil && indexRaceResult.atIndex(1)?.numberOfItems == 2, "Mid-poll window closures throwing -1719 (errAEIllegalIndex) must be skipped instead of failing automation")

        // Non-tab auxiliary windows (close-confirmation alert sheets, Settings, Inspector) throw -10000
        // (NSUnknownKeyException) when queried for `tabs` after `id` succeeds; they must be skipped cleanly
        // without aborting healthy sibling windows.
        let sheetWindowSnapshot = snapshot.replacingOccurrences(
            of: "if (count of fixtureTabs of currentWindow) > 0 then",
            with: "if currentID is 12 then error \"NSUnknownKeyException: tabs\" number -10000\nif (count of fixtureTabs of currentWindow) > 0 then"
        )
        error = nil
        let sheetResult = NSAppleScript(source: fixture + "\n" + sheetWindowSnapshot)!.executeAndReturnError(&error)
        expect(
            error == nil
                && sheetResult.atIndex(1)?.numberOfItems == 1
                && sheetResult.atIndex(1)?.atIndex(1)?.atIndex(1)?.int32Value == 14,
            "Alert sheets and utility windows without a tabs property must be skipped while preserving live windows"
        )

        let deniedTabSnapshot = snapshot.replacingOccurrences(
            of: "if (count of fixtureTabs of currentWindow) > 0 then",
            with: "error \"Not authorized\" number -1743\nif (count of fixtureTabs of currentWindow) > 0 then"
        )
        error = nil
        _ = NSAppleScript(source: fixture + "\n" + deniedTabSnapshot)!.executeAndReturnError(&error)
        expect((error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -1743,
               "Automation permission denial (-1743) during tab inspection must still propagate")

        for number in [-1743, -10000] {
            let failingSnapshot = snapshot.replacingOccurrences(of: "set currentID to fixtureID of currentWindow", with: "error \"Unexpected window read failure\" number \(number)")
            error = nil
            _ = NSAppleScript(source: fixture + "\n" + failingSnapshot)!.executeAndReturnError(&error)
            expect((error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue == number, "Snapshot filtering must propagate permission failures and unexpected AppleEvent errors (\(number))")
        }
    }

    @MainActor
    static func singleWindowFixtures(_ source: String) {
        func runFixture(cols: Int, rows: Int, bounds: [Int], visible: Bool = true, miniaturized: Bool = false, recenter: Bool = false) -> NSAppleEventDescriptor {
            let boundsLiteral = "{\(bounds.map(String.init).joined(separator: ", "))}"
            let fixture = """
            script targetWindow
                property fixtureTabs : {1}
                property fixtureVisible : \(visible ? "true" : "false")
                property fixtureMiniaturized : \(miniaturized ? "true" : "false")
                property fixtureCols : \(cols)
                property fixtureRows : \(rows)
                property fixtureBounds : \(boundsLiteral)
            end script
            script windowSource
                property fixtureDefaultCols : 120
                property fixtureDefaultRows : 30
                property fixtureTargetWindow : targetWindow
            end script
            """
            let adapted = source
                .replacingOccurrences(of: "set forceRecenter to false", with: "set forceRecenter to \(recenter ? "true" : "false")")
                .replacingOccurrences(of: "tell application id \"com.apple.Terminal\"", with: "tell windowSource")
                .replacingOccurrences(of: "number of columns of default settings", with: "fixtureDefaultCols of windowSource")
                .replacingOccurrences(of: "number of rows of default settings", with: "fixtureDefaultRows of windowSource")
                .replacingOccurrences(of: "first window whose id is currentID", with: "fixtureTargetWindow of windowSource")
                .replacingOccurrences(of: "tabs of currentWindow", with: "fixtureTabs of currentWindow")
                .replacingOccurrences(of: "miniaturized of currentWindow", with: "fixtureMiniaturized of currentWindow")
                .replacingOccurrences(of: "visible of currentWindow", with: "fixtureVisible of currentWindow")
                .replacingOccurrences(
                    of: "set number of columns of selected tab of currentWindow to defaultCols",
                    with: "set fixtureCols of currentWindow to defaultCols\nset fixtureBounds of currentWindow to {item 1 of (fixtureBounds of currentWindow), item 2 of (fixtureBounds of currentWindow), (item 1 of (fixtureBounds of currentWindow)) + defaultCols * 7 + 20, item 4 of (fixtureBounds of currentWindow)}"
                )
                .replacingOccurrences(
                    of: "set number of rows of selected tab of currentWindow to defaultRows",
                    with: "set fixtureRows of currentWindow to defaultRows\nset fixtureBounds of currentWindow to {item 1 of (fixtureBounds of currentWindow), item 2 of (fixtureBounds of currentWindow), item 3 of (fixtureBounds of currentWindow), (item 2 of (fixtureBounds of currentWindow)) + defaultRows * 16 + 40}"
                )
                .replacingOccurrences(of: "number of columns of selected tab of currentWindow", with: "fixtureCols of currentWindow")
                .replacingOccurrences(of: "number of rows of selected tab of currentWindow", with: "fixtureRows of currentWindow")
                .replacingOccurrences(of: "bounds of currentWindow", with: "fixtureBounds of currentWindow")
                .replacingOccurrences(of: "return count of targetWindowIDs", with: "return {fixtureCols of targetWindow, fixtureRows of targetWindow, fixtureBounds of targetWindow, fixtureVisible of targetWindow, fixtureMiniaturized of targetWindow}")
            var error: NSDictionary?
            let result = NSAppleScript(source: fixture + "\n" + adapted)!.executeAndReturnError(&error)
            expect(error == nil, "Single-window AppleScript fixture must execute cleanly: \(error?.description ?? "")")
            return result
        }

        // Brand-new single window (0 -> 1) already at default 120x30 on screen keeps exact native bounds.
        let untouched = runFixture(cols: 120, rows: 30, bounds: [180, 90, 1040, 610])
        let untouchedBounds = untouched.atIndex(3)
        expect(
            untouched.atIndex(1)?.int32Value == 120
                && untouched.atIndex(2)?.int32Value == 30
                && untouchedBounds?.atIndex(1)?.int32Value == 180
                && untouchedBounds?.atIndex(2)?.int32Value == 90
                && untouchedBounds?.atIndex(3)?.int32Value == 1040
                && untouchedBounds?.atIndex(4)?.int32Value == 610,
            "A newly opened single window already at system default size must not be maximized or moved"
        )

        // Surviving single window after closing from 2 -> 1 restores to 120x30 and recenters within screenBounds {0, 30, 1200, 830}.
        let restored = runFixture(cols: 97, rows: 45, bounds: [600, 30, 1200, 830], visible: false, miniaturized: true, recenter: true)
        let restoredBounds = restored.atIndex(3)
        expect(
            restored.atIndex(1)?.int32Value == 120
                && restored.atIndex(2)?.int32Value == 30
                && restoredBounds?.atIndex(1)?.int32Value == 170
                && restoredBounds?.atIndex(2)?.int32Value == 170
                && restoredBounds?.atIndex(3)?.int32Value == 1030
                && restoredBounds?.atIndex(4)?.int32Value == 690
                && restored.atIndex(4)?.booleanValue == true
                && restored.atIndex(5)?.booleanValue == false,
            "Closing down to one window must restore default 120x30 dimensions and center instead of filling the screen"
        )

        // Defense-in-depth: if a window already spans full display bounds in AppleScript, never overwrite its cols/rows/bounds.
        var fullScreenScripts: [String] = []
        let fsScriptManager = TerminalManager(scriptExecutor: { scriptSource in
            fullScreenScripts.append(scriptSource)
            return (.init(int32: 1), nil)
        })
        expect(
            fsScriptManager.applySingleWindowDefaultSize(
                windowID: 12,
                within: CGRect(x: 0, y: 30, width: 1200, height: 800),
                fullDisplayBounds: CGRect(x: 0, y: 0, width: 1200, height: 830),
                safeTopInset: 32,
                recenter: true
            ),
            "Single-window script with fullDisplayBounds must compile and execute"
        )
        let guardedFixtureSource = fullScreenScripts[0]
        let guardedFixture = """
        script targetWindow
            property fixtureTabs : {1}
            property fixtureVisible : true
            property fixtureMiniaturized : false
            property fixtureCols : 207
            property fixtureRows : 56
            property fixtureBounds : {0, 0, 1200, 830}
        end script
        script windowSource
            property fixtureDefaultCols : 120
            property fixtureDefaultRows : 30
            property fixtureTargetWindow : targetWindow
        end script
        """
        let adaptedGuarded = guardedFixtureSource
            .replacingOccurrences(of: "tell application id \"com.apple.Terminal\"", with: "tell windowSource")
            .replacingOccurrences(of: "number of columns of default settings", with: "fixtureDefaultCols of windowSource")
            .replacingOccurrences(of: "number of rows of default settings", with: "fixtureDefaultRows of windowSource")
            .replacingOccurrences(of: "first window whose id is currentID", with: "fixtureTargetWindow of windowSource")
            .replacingOccurrences(of: "tabs of currentWindow", with: "fixtureTabs of currentWindow")
            .replacingOccurrences(of: "miniaturized of currentWindow", with: "fixtureMiniaturized of currentWindow")
            .replacingOccurrences(of: "visible of currentWindow", with: "fixtureVisible of currentWindow")
            .replacingOccurrences(of: "number of columns of selected tab of currentWindow", with: "fixtureCols of currentWindow")
            .replacingOccurrences(of: "number of rows of selected tab of currentWindow", with: "fixtureRows of currentWindow")
            .replacingOccurrences(of: "bounds of currentWindow", with: "fixtureBounds of currentWindow")
            .replacingOccurrences(of: "return count of targetWindowIDs", with: "return {fixtureCols of targetWindow, fixtureRows of targetWindow, fixtureBounds of targetWindow}")
        var guardedError: NSDictionary?
        let guardedResult = NSAppleScript(source: guardedFixture + "\n" + adaptedGuarded)!.executeAndReturnError(&guardedError)
        let guardedBounds = guardedResult.atIndex(3)
        expect(
            guardedError == nil
                && guardedResult.atIndex(1)?.int32Value == 207
                && guardedResult.atIndex(2)?.int32Value == 56
                && guardedBounds?.atIndex(1)?.int32Value == 0
                && guardedBounds?.atIndex(2)?.int32Value == 0
                && guardedBounds?.atIndex(3)?.int32Value == 1200
                && guardedBounds?.atIndex(4)?.int32Value == 830,
            "AppleScript defense-in-depth must leave fullscreen window cols, rows, and bounds completely untouched"
        )
    }

    @MainActor
    static func shortcutFailures() {
        expect(GlobalShortcut.allCases.count == 6, "All five shortcut choices and disabled must remain available")
        expect(Set(GlobalShortcut.allCases.map(\.menuTitle)).count == 6, "Shortcut menu choices must have distinct labels")
        expect(GlobalShortcut.commandP.displayName == "⌘P" && GlobalShortcut.commandO.displayName == "⌘O", "Print/open shortcut warnings must match key choices")
        expect(GlobalHotKeyController.registrationFailure(.commandO, status: OSStatus(eventHotKeyExistsErr)).contains("占用"), "Exclusive-key conflicts must identify the conflict")
        let unexpected = GlobalHotKeyController.registrationFailure(.commandO, status: -50)
        expect(unexpected.contains("-50") && !unexpected.contains("占用"), "Non-conflict errors must retain OSStatus instead of falsely blaming another app")
        // Do not register any global key or persist a real user preference.
        GlobalHotKeyController.shared.setShortcut(.disabled, persist: false)
        expect(GlobalHotKeyController.shared.selectedShortcut == .disabled && GlobalHotKeyController.shared.registrationError == nil, "Disabling an unregistered shortcut must not leave an error")
        GlobalHotKeyController.shared.reapplyCurrentShortcutAfterTransition()
        expect(GlobalHotKeyController.shared.selectedShortcut == .disabled && GlobalHotKeyController.shared.registrationError == nil, "Wake recovery must not re-register a disabled shortcut")
    }

    static func receiptValidation() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("termyes-receipt-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let receipt = root.appendingPathComponent("claude.json")
        func result(_ text: String) throws -> String? {
            try text.write(to: receipt, atomically: true, encoding: .utf8)
            return ScheduledContinueController.awaitWindowContinue(.claude, resultDirectory: root.path, timeout: 0.1)
        }
        try expect(try result(#"{"code":0,"hasReply":true,"detail":null}"#) == nil, "A completed successful receipt must be accepted")
        try expect(try result(#"{"code":0,"hasReply":true,"detail":"warning only"}"#) == nil, "Warnings must not invalidate a real successful stdout reply")
        try expect(try result(#"{"code":0,"hasReply":false,"detail":null}"#) != nil, "A zero exit without a reply must fail")
        try expect(try result(#"{"code":0,"hasReply":false,"detail":"stderr only"}"#)?.contains("stderr only") == true, "Stderr-only failures must remain visible without counting as a reply")
        try expect(try result(#"{"code":7,"hasReply":true,"detail":"authentication failed"}"#)?.contains("authentication failed") == true, "A reply cannot hide the nonzero CLI exit code")
        try expect(try result(#"{"code":-1,"hasReply":false,"detail":"执行超时"}"#)?.contains("超时") == true, "Helper timeout diagnostics must survive receipt parsing")
        for invalid in ["not JSON", "[]", "{}", #"{"code":"0","hasReply":true}"#, #"{"code":0,"hasReply":"true"}"#, #"{"code":false,"hasReply":true}"#, #"{"code":0,"hasReply":1}"#, #"{"code":0,"hasReply":true,"detail":17}"#] {
            try expect(try result(invalid) != nil, "Malformed or wrong-type receipts must not masquerade as success: \(invalid)")
        }
        // A successful receipt belonging to another client is not this client's reply.
        try #"{"code":0,"hasReply":true,"detail":null}"#.write(to: receipt, atomically: true, encoding: .utf8)
        try fm.moveItem(at: receipt, to: root.appendingPathComponent("codex.json"))
        let start = Date()
        let missing = ScheduledContinueController.awaitWindowContinue(.claude, resultDirectory: root.path, timeout: 0.1)
        expect(missing?.contains("超时") == true && Date().timeIntervalSince(start) < 1, "Missing per-client receipts must time out within the configured bound")
    }

    @MainActor
    static func scheduledContinue() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("termyes-menu-regression-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let suite = "termyes-menu-regression.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func write(_ name: String, _ text: String) throws {
            try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        func remove(_ name: String) {
            try? fm.removeItem(at: root.appendingPathComponent(name))
        }
        func exists(_ name: String) -> Bool {
            fm.fileExists(atPath: root.appendingPathComponent(name).path)
        }
        func callCount(_ agent: ContinueAgent) -> Int {
            let text = (try? String(contentsOf: root.appendingPathComponent(agent.rawValue + "-calls"), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").count
        }
        let agentScript = """
        #!/bin/sh
        agent=$(/usr/bin/basename "$0")
        /usr/bin/printf '%s\\n' "$HOME" "$PATH" > "$HOME/$agent-env"
        /usr/bin/printf 'request\\n' >> "$HOME/$agent-calls"
        /usr/bin/touch "$HOME/$agent-started"
        /bin/cat > "$HOME/$agent-stdin"
        mode_file="$HOME/$agent-request-mode"
        if [ ! -f "$mode_file" ]; then mode_file="$HOME/request-mode"; fi
        mode=$(/bin/cat "$mode_file")
        case "$mode" in
          delay) /bin/sleep 0.3; /usr/bin/printf 'received\\n' ;;
          slow) /bin/sleep 1; /usr/bin/printf 'received\\n' ;;
          empty) exit 0 ;;
          stderr) /usr/bin/printf 'warning only\\n' >&2 ;;
          fail) /usr/bin/printf 'partial reply\\n'; /usr/bin/printf 'authentication failed\\n' >&2; exit 7 ;;
          *) /usr/bin/printf 'received\\n' ;;
        esac
        """
        for agent in ContinueAgent.allCases {
            let name = ".local/bin/\(agent.rawValue)"
            try write(name, agentScript)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent(name).path)
            expect(agent.executablePath(home: root.path) == root.appendingPathComponent(name).path, "Temporary HOME wrappers must precede installed agents")
        }
        let managerURL = root.appendingPathComponent("fake-manage.py")
        try write("fake-manage.py", """
        import os, sys, time
        from pathlib import Path
        home = Path(os.environ['HOME'])
        assert sys.argv[1] == 'ensure' and sys.argv[2] in ('claude', 'codex')
        (home / 'ensure-started').touch()
        mode = (home / 'ensure-mode').read_text()
        if mode == 'delay': time.sleep(0.3)
        if mode == 'fail' or mode == 'fail-' + sys.argv[2]:
            print('fake guard permission denied', file=sys.stderr)
            sys.exit(8)
        print('ready')
        """)
        try write("ensure-mode", "success")
        try write("request-mode", "success")
        var windowFailures: [ContinueAgent: String] = [:]
        var windowCalls = 0
        var closeCalls = 0
        var closedAgents: [ContinueAgent] = []
        var openedAgents: [[ContinueAgent]] = []
        var resultDirectories: [String] = []
        var fakeWindows: [Task<Void, Never>] = []
        let controller = ScheduledContinueController(defaults: defaults, home: root.path, manager: managerURL.path, openAgentWindows: { agents, script, resultDirectory in
            windowCalls += 1
            openedAgents.append(agents)
            resultDirectories.append(resultDirectory)
            expect(script == root.appendingPathComponent("continue_task.py").path, "Windows must receive the bundled continue helper, not the guard manager")
            let directory = URL(fileURLWithPath: resultDirectory)
            expect(directory.resolvingSymlinksInPath().path == resultDirectory, "Result directories must be canonical before reaching Terminal")
            let attributes = try! fm.attributesOfItem(atPath: resultDirectory)
            expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700, "Window receipts must live in an owner-only directory")
            for agent in agents where windowFailures[agent] == nil {
                // Emulate a dedicated window with only the temporary fake executable.
                // Production helper CLI/environment contracts are tested separately in Python.
                fakeWindows.append(Task.detached {
                    let execution = ScheduledContinueController.run(root.appendingPathComponent(".local/bin/" + agent.rawValue).path, [], home: root.path)
                    let record: [String: Any] = [
                        "code": Int(execution.code),
                        "hasReply": execution.hasReply,
                        "detail": execution.detail.map { $0 as Any } ?? NSNull(),
                        "reply": execution.hasReply ? "fake-reply-\(agent.rawValue)" : NSNull(),
                        "cwd": root.path,
                    ]
                    do {
                        let data = try JSONSerialization.data(withJSONObject: record)
                        let temporary = directory.appendingPathComponent("." + agent.rawValue + ".writing")
                        expect(fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]), "Fake windows must create private receipt files")
                        try fm.moveItem(at: temporary, to: directory.appendingPathComponent(agent.rawValue + ".json"))
                    } catch {
                        expect(false, "Fake window could not publish its receipt: \(error)")
                    }
                })
            }
            return agents.compactMap { agent in windowFailures[agent].map { agent.rawValue + "：" + $0 } }
        }, closeAgentWindow: { agent in
            closedAgents.append(agent)
        }, closeAgentWindows: {
            closeCalls += 1
        })
        defer { controller.setWindowSchedule(minutes: nil, agents: []) }
        expect(controller.windowStartMinutes == nil && controller.windowAgents == [.claude, .codex], "A new schedule must be disabled and default to both supported agents")
        controller.continueNow()
        await waitUntil { !controller.continuing }
        expect(controller.lastContinueStatus == "继续请求成功（2/2）" && controller.lastContinueDetail == nil, "Manual continue must consume the two window receipts")
        expect(controller.lastContinueReport?.contains("fake-reply-claude") == true && controller.lastContinueReport?.contains("fake-reply-codex") == true,
               "TY-12: Completed continue round must retain actual reply text for post-window viewing")
        expect(ScheduledContinueController.loadSavedReport(home: root.path)?.contains("fake-reply-claude") == true,
               "TY-12: Saved 0600 continue report must survive after temporary resultDirectory removal")
        expect(Set(closedAgents) == Set(ContinueAgent.allCases), "Successful Agent windows must close as soon as their receipts arrive")
        expect(closeCalls == 1, "A finished manual continue must close the dedicated windows it opened")
        expect(controller.windowStartMinutes == nil && defaults.object(forKey: "autoContinueWindowAnchorDate") == nil && controller.nextContinueDate == nil && scheduledTimer(controller) == nil, "Manual continue must not enable a timer, advertise a next firing, or create an anchor")
        expect(callCount(.claude) == 1 && callCount(.codex) == 1 && windowCalls == 1, "Only the fake windows may make a request; no second background model request is allowed")
        for agent in ContinueAgent.allCases {
            let env = try String(contentsOf: root.appendingPathComponent(agent.rawValue + "-env"), encoding: .utf8)
            expect(env.hasPrefix(root.path + "\n" + root.path + "/.local/bin:"), "Fake processes must remain in temporary HOME with wrapper precedence")
            try expect(try Data(contentsOf: root.appendingPathComponent(agent.rawValue + "-stdin")).isEmpty, "Noninteractive requests must receive EOF on stdin")
        }
        expect(!fm.fileExists(atPath: resultDirectories.last!), "Finished continue directories must be removed")
        controller.setWindowSchedule(minutes: -1, agents: [.claude])
        controller.setWindowSchedule(minutes: 1440, agents: [.claude])
        controller.setWindowSchedule(minutes: 600, agents: [])
        expect(controller.windowStartMinutes == nil, "Invalid minutes/empty selections must not enable the schedule")
        controller.setWindowSchedule(minutes: 600, agents: [.claude])
        let anchor = defaults.object(forKey: "autoContinueWindowAnchorDate") as? Date
        expect(anchor != nil && controller.windowScheduleDescription == "10:00", "Valid settings must persist an anchor and expose their menu label")
        let beforeAgentConfirmation = Date()
        controller.setWindowSchedule(minutes: 600, agents: [.codex])
        let afterAgentConfirmation = Date()
        let confirmedAnchor = defaults.object(forKey: "autoContinueWindowAnchorDate") as? Date
        expect(confirmedAnchor == ContinueSchedule.firstAnchor(minutes: 600, after: beforeAgentConfirmation) || confirmedAnchor == ContinueSchedule.firstAnchor(minutes: 600, after: afterAgentConfirmation), "Confirming only an agent change must also start at the next selected HH:mm")
        expectScheduledTimer(controller)
        expect(defaults.stringArray(forKey: "autoContinueWindowAgents") == ["codex"], "Selections must persist deterministically")
        let restored = ScheduledContinueController(defaults: defaults, home: root.path, manager: managerURL.path, openAgentWindows: { _, _, _ in [] }, closeAgentWindows: {
            expect(false, "Restoring saved settings must not close any window")
        })
        defer { restored.setWindowSchedule(minutes: nil, agents: []) }
        expect(restored.windowStartMinutes == 600 && restored.windowAgents == [.codex], "Saved schedule settings must restore")
        controller.setWindowSchedule(minutes: 600, agents: [.claude, .codex])
        let beforeTimer = windowCalls
        let beforeTimerClose = closeCalls
        trigger(controller)
        await waitUntil { !controller.continuing }
        expect(controller.lastContinueStatus == "继续请求成功（2/2）" && windowCalls == beforeTimer + 1, "Timer continue must share the dedicated-window receipt path")
        expect(closeCalls == beforeTimerClose + 1, "A finished timer continue must also close its windows")
        expectScheduledTimer(controller)
        expect(callCount(.claude) == 2 && callCount(.codex) == 2, "Each timer firing must make exactly one request per selected agent")
        expect(ScheduledContinueController.ensureReady(.claude, home: root.path, manager: nil) == "缺少守卫管理器", "A missing bundled manager must be a visible prerequisite failure")
        controller.setWindowSchedule(minutes: 600, agents: [.claude])
        for mode in ["empty", "stderr"] {
            try write("request-mode", mode)
            controller.continueNow()
            await waitUntil { !controller.continuing }
            expect(controller.lastContinueStatus?.contains("1 项失败") == true, "Guard stdout, empty stdout, or stderr alone must not count as a model reply")
            if mode == "stderr" { expect(controller.lastContinueDetail?.contains("warning only") == true, "Stderr-only diagnostics must remain visible") }
        }
        try write("request-mode", "fail")
        let closedBeforeFailure = closedAgents.count
        controller.continueNow()
        await waitUntil { !controller.continuing }
        expect(controller.lastContinueDetail?.contains("authentication failed") == true && controller.lastContinueStatus?.contains("0/1") == true, "A nonzero window request must fail even after returning partial stdout")
        expect(closedAgents.count == closedBeforeFailure + 1 && closedAgents.last == .claude, "A failed Agent window must close after publishing its failure receipt")
        try write("ensure-mode", "fail")
        let beforeFailure = windowCalls
        let beforeGuardFailure = callCount(.claude)
        controller.continueNow()
        await waitUntil { !controller.continuing }
        expect(windowCalls == beforeFailure && callCount(.claude) == beforeGuardFailure, "Guard failures must prevent window opening and all requests")
        expect(controller.lastContinueDetail?.contains("fake guard permission denied") == true, "Guard failures must preserve stderr")
        try write("ensure-mode", "fail-codex")
        try write("request-mode", "success")
        controller.setWindowSchedule(minutes: 600, agents: [.claude, .codex])
        let beforeCodex = callCount(.codex)
        controller.continueNow()
        await waitUntil { !controller.continuing }
        expect(openedAgents.last == [.claude] && callCount(.codex) == beforeCodex && controller.lastContinueStatus?.contains("1/2") == true, "A partial readiness failure must only open the ready client's window")
        try write("ensure-mode", "success")
        windowFailures = [.claude: "fake automation denied"]
        let beforeClaude = callCount(.claude)
        controller.continueNow()
        await waitUntil { !controller.continuing }
        expect(callCount(.claude) == beforeClaude && controller.lastContinueStatus?.contains("1/2") == true && controller.lastContinueDetail?.contains("fake automation denied") == true, "Partial window failures must skip unopened clients and promptly report the other receipt")
        controller.setWindowSchedule(minutes: 600, agents: [.claude])
        controller.continueNow()
        await waitUntil { !controller.continuing }
        expect(controller.lastContinueStatus?.contains("0/1") == true && callCount(.claude) == beforeClaude, "A denied window must not trigger a background fallback or wait for a nonexistent receipt")
        windowFailures = [:]
        controller.setWindowSchedule(minutes: 601, agents: [.claude])
        try write("ensure-mode", "delay")
        remove("ensure-started")
        let beforeCancelledCheck = windowCalls
        controller.continueNow()
        await waitUntil { exists("ensure-started") }
        controller.setWindowSchedule(minutes: 602, agents: [.claude])
        await waitUntil { !controller.continuing }
        expect(windowCalls == beforeCancelledCheck && controller.lastContinueStatus == nil, "Changing time during readiness must abandon the round before opening a window")
        try write("ensure-mode", "success")
        try write("request-mode", "delay")
        remove("claude-started")
        let beforeDelayed = windowCalls
        let beforeDelayedRequest = callCount(.claude)
        controller.continueNow()
        await waitUntil { exists("claude-started") }
        controller.continueNow()
        trigger(controller)
        controller.setWindowSchedule(minutes: nil, agents: [.claude])
        await waitUntil { !controller.continuing }
        expect(windowCalls == beforeDelayed + 1 && callCount(.claude) == beforeDelayedRequest + 1, "Manual and timer continue must share the same reentrancy guard")
        expect(controller.lastContinueStatus == nil && controller.lastContinueDetail == nil, "A disabled schedule must not be overwritten by its in-flight window receipt")
        expect(defaults.object(forKey: "autoContinueWindowAnchorDate") == nil && controller.windowScheduleDescription == "关闭" && controller.nextContinueDate == nil && scheduledTimer(controller) == nil, "Disable must remove its anchor and timer, clear the next firing, and report disabled")
        controller.setWindowSchedule(minutes: 603, agents: [.claude])
        remove("claude-started")
        controller.continueNow()
        await waitUntil { exists("claude-started") }
        controller.setWindowSchedule(minutes: 604, agents: [.codex])
        await waitUntil { !controller.continuing }
        expect(controller.lastContinueStatus == nil, "Changing agents must not publish an obsolete window success")
        try write("request-mode", "success")
        let nextBeforeManual = controller.nextContinueDate
        let anchorBeforeManual = defaults.object(forKey: "autoContinueWindowAnchorDate") as? Date
        let timerBeforeManual = scheduledTimer(controller)
        controller.continueNow()
        await waitUntil { !controller.continuing }
        expect(openedAgents.last == [.codex] && controller.lastContinueStatus == "继续请求成功（1/1）", "A subsequent round must only use the current selection")
        expect(nextBeforeManual != nil && controller.nextContinueDate == nextBeforeManual && scheduledTimer(controller) === timerBeforeManual && defaults.object(forKey: "autoContinueWindowAnchorDate") as? Date == anchorBeforeManual, "Manual continue must not reset the confirmed anchor or replace/change its next timer")
        expectScheduledTimer(controller)
        try write("claude-request-mode", "slow")
        try write("codex-request-mode", "success")
        controller.setWindowSchedule(minutes: 605, agents: [.claude, .codex])
        let closedBeforeStaggered = closedAgents.count
        controller.continueNow()
        await waitUntil { closedAgents.dropFirst(closedBeforeStaggered).contains(.codex) }
        expect(controller.continuing && !closedAgents.dropFirst(closedBeforeStaggered).contains(.claude), "A completed Agent window must close while another Agent is still running")
        await waitUntil { !controller.continuing }
        expect(Set(closedAgents.dropFirst(closedBeforeStaggered)) == Set(ContinueAgent.allCases), "The remaining Agent window must close when its result arrives")
        remove("claude-request-mode")
        remove("codex-request-mode")
        expect(Set(resultDirectories).count == resultDirectories.count, "Every continue round must have an isolated result directory; stale receipts cannot be reused")
        expect(resultDirectories.allSatisfy { !fm.fileExists(atPath: $0) }, "Success, failure, and cancelled window result directories must all be cleaned")
        for task in fakeWindows { await task.value }
        let missing = ScheduledContinueController.run(root.appendingPathComponent("missing-executable").path, [], home: root.path)
        expect(missing.code == -1 && missing.detail != nil, "Launch errors must retain their underlying diagnostic")
        let beforeTimeout = Date()
        let timeout = ScheduledContinueController.run("/usr/bin/python3", ["-c", "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)"], home: root.path, timeout: 0.2)
        expect(timeout.code == -1 && timeout.detail?.contains("超时") == true, "A child ignoring SIGTERM must still produce a timeout failure")
        expect(Date().timeIntervalSince(beforeTimeout) < 5, "Timeout escalation must bound the blocking wait")
    }

    @MainActor
    static func watchdogTabIdentityIsolation() {
        var selectedTTY = "/dev/ttys041"
        var writesToTab: [String] = []
        var usedUnboundSelectedTabWrite = false
        let manager = TerminalManager(
            scriptExecutor: { source in
                var compileErr: NSDictionary?
                expect(NSAppleScript(source: source)!.compileAndReturnError(&compileErr),
                       "Watchdog AppleScript must compile cleanly: \(compileErr?.description ?? source)")
                if source.contains("return {winName, tabTTY, tabBusy, tabProcs, tabContents}") {
                    if source.contains("whose tty is") && !source.contains(selectedTTY) {
                        return (.list(), nil)
                    }
                    let list = NSAppleEventDescriptor.list()
                    list.insert(.init(string: "codex"), at: 1)
                    list.insert(.init(string: selectedTTY), at: 2)
                    list.insert(.init(boolean: true), at: 3)
                    let procs = NSAppleEventDescriptor.list()
                    procs.insert(.init(string: "codex"), at: 1)
                    list.insert(procs, at: 4)
                    list.insert(.init(string: "stream disconnected on \(selectedTTY)"), at: 5)
                    return (list, nil)
                }
                if source.contains("return {\"READY\", tabProcs}") {
                    if !source.contains("whose tty is \"\(selectedTTY)\"") {
                        let mismatch = NSAppleEventDescriptor.list()
                        mismatch.insert(.init(string: "当前窗口已切换到其他标签页，已取消向旧会话发送输入"), at: 1)
                        mismatch.insert(.list(), at: 2)
                        return (mismatch, nil)
                    }
                    let ok = NSAppleEventDescriptor.list()
                    ok.insert(.init(string: "READY"), at: 1)
                    let procs = NSAppleEventDescriptor.list()
                    procs.insert(.init(string: "codex"), at: 1)
                    ok.insert(procs, at: 2)
                    return (ok, nil)
                }
                if source.contains("do script ") {
                    if source.contains("in selected tab of targetWindow") {
                        usedUnboundSelectedTabWrite = true
                    }
                    if !source.contains("whose tty is \"\(selectedTTY)\"") {
                        return (.init(string: "当前窗口已切换到其他标签页，已取消发送"), nil)
                    }
                    writesToTab.append(selectedTTY)
                    return (.init(string: ""), nil)
                }
                return (.init(string: ""), nil)
            },
            rendersBadges: false
        )
        let obsA = manager.readWatchdogObservation(windowID: 101)
        expect(obsA?.tty == "/dev/ttys041" && obsA?.target.agentProcess == "codex",
               "TY-07: Initial read must capture concrete tab TTY and supported Agent identity")
        // User switches window 101 to Tab B (/dev/ttys042) before sendWatchdogInput runs!
        selectedTTY = "/dev/ttys042"
        let err = manager.sendWatchdogInput(target: obsA!.target, text: "重试")
        expect(err != nil && writesToTab.isEmpty && !usedUnboundSelectedTabWrite,
               "TY-07: Switching selected tab to B must cancel send without writing to Tab B")
        expect(manager.readWatchdogObservation(windowID: 101, expectedTTY: "/dev/ttys041") == nil,
               "TY-07: Bound tab read must return nil when another tab is active")
        // Switch back to Tab A -> verified target send succeeds on Tab A!
        selectedTTY = "/dev/ttys041"
        expect(manager.sendWatchdogInput(target: obsA!.target, text: "重试") == nil && writesToTab == ["/dev/ttys041"],
               "TY-07: Verified target send writes only to bound Tab A")
    }

    @MainActor
    static func trigger(_ controller: ScheduledContinueController) {
        controller.perform(NSSelectorFromString("windowOpened"))
    }

    @MainActor
    static func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        expect(condition(), "Asynchronous continue should finish within the fake-process deadline")
    }
}
