@preconcurrency import AppKit
import Combine
import Darwin
import os

@MainActor
final class TerminalManager: NSObject, ObservableObject {
    static let shared = TerminalManager()

    enum Phase: Equatable {
        case starting
        case needsAutomationPermission
        case hidden
        case visible
        case terminalNotRunning
        case error(String)
    }

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var terminalWindowCount = 0
    @Published private(set) var automationAuthorized = true
    @Published private(set) var isLayoutAligned = true

    private let terminalBundleIdentifier = "com.apple.Terminal"
    private let logger = Logger(subsystem: "io.github.zzusec.termosaic", category: "TerminalManager")
    private let pollInterval: TimeInterval = 0.2
    private var pollTimer: Timer?
    private var menuTrackingObservers: [NSObjectProtocol] = []
    private var environmentObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    struct TerminalWindowState: Equatable {
        let id: Int
        let visible: Bool
        let miniaturized: Bool
    }

    struct WindowServerSnapshot: Equatable {
        let candidateIDs: Set<Int>
        let onScreenIDs: Set<Int>
        let boundsByID: [Int: CGRect]
        let obscuringBoundsByID: [Int: [CGRect]]
        let frontmostCandidateID: Int?

        init(
            candidateIDs: Set<Int>,
            onScreenIDs: Set<Int>? = nil,
            boundsByID: [Int: CGRect] = [:],
            obscuringBoundsByID: [Int: [CGRect]] = [:],
            frontmostCandidateID: Int? = nil
        ) {
            self.candidateIDs = candidateIDs
            self.onScreenIDs = onScreenIDs ?? candidateIDs
            self.boundsByID = boundsByID
            self.obscuringBoundsByID = obscuringBoundsByID
            self.frontmostCandidateID = frontmostCandidateID
        }
    }

    private struct DriftSignature: Equatable {
        let windowIDs: [Int]
        let actualFrames: [CGRect]
        let screenFrame: CGRect
    }

    private struct IncompleteSnapshotSignature: Equatable {
        let candidateIDs: Set<Int>
        let liveIDs: Set<Int>
    }

    private var continueWindowIDs: [ContinueAgent: Int] = [:]
    private var lastTiledWindowIDs: [Int] = []
    private var lastWindowServerCandidateIDs: Set<Int>?
    private var lastTiledScreenFrame: CGRect?
    private var expectedPackedBounds: [Int: CGRect] = [:]
    private var settledTiledBounds: [Int: CGRect] = [:]
    private var lastAttemptedDriftSignature: DriftSignature?
    private var consecutiveUnchangedDriftAttempts = 0
    private var lastIncompleteSnapshotSignature: IncompleteSnapshotSignature?
    private var consecutiveIncompleteSnapshotCount = 0
    private var tilePassGeneration: UInt64 = 0
    private var workspacePollGeneration: UInt64 = 0
    private var lastKnownTerminalPID: pid_t = 0
    private var cachedSnapshotScript: NSAppleScript?
    private var lastLayoutWriteTime: Date = .distantPast
    private var needsEnvironmentRetile = false
    private var orderedWindowIDs: [Int] = []
    private var targetScreen: NSScreen?
    private var started = false
    private var dashboardRequested = false
    private var isTerminalCurrentlyActive = false

    private let badgeController: WindowBadgeController
    private let layoutSettleGraceInterval: TimeInterval
    private let scriptExecutor: ((String) -> (NSAppleEventDescriptor, NSDictionary?))?
    private let windowServerSnapshot: (() -> Set<Int>?)?
    private let windowServerDetails: (() -> WindowServerSnapshot?)?
    private let visibleFrame: (() -> CGRect?)?
    private let primaryScreenMaxY: (() -> CGFloat?)?
    private let mouseButtonsPressed: (() -> Bool)?
    private let terminalProcessSnapshot: (() -> (pid: pid_t, isHidden: Bool, isActive: Bool)?)?
    private let processAlive: ((pid_t) -> Bool)?

    init(
        scriptExecutor: ((String) -> (NSAppleEventDescriptor, NSDictionary?))? = nil,
        windowServerSnapshot: (() -> Set<Int>?)? = nil,
        windowServerDetails: (() -> WindowServerSnapshot?)? = nil,
        visibleFrame: (() -> CGRect?)? = nil,
        primaryScreenMaxY: (() -> CGFloat?)? = nil,
        mouseButtonsPressed: (() -> Bool)? = nil,
        terminalProcessSnapshot: (() -> (pid: pid_t, isHidden: Bool, isActive: Bool)?)? = nil,
        processAlive: ((pid_t) -> Bool)? = nil,
        layoutSettleGraceInterval: TimeInterval? = nil,
        rendersBadges: Bool? = nil
    ) {
        let isInjectedTestInstance = scriptExecutor != nil
            || windowServerSnapshot != nil
            || windowServerDetails != nil
            || visibleFrame != nil
            || terminalProcessSnapshot != nil
        self.scriptExecutor = scriptExecutor
        self.windowServerSnapshot = windowServerSnapshot
        self.windowServerDetails = windowServerDetails
        self.visibleFrame = visibleFrame
        self.primaryScreenMaxY = primaryScreenMaxY
        self.mouseButtonsPressed = mouseButtonsPressed
        self.terminalProcessSnapshot = terminalProcessSnapshot
        self.processAlive = processAlive
        self.layoutSettleGraceInterval = layoutSettleGraceInterval ?? (isInjectedTestInstance ? 0 : 0.24)
        self.badgeController = WindowBadgeController(rendersPanels: rendersBadges ?? !isInjectedTestInstance)
        super.init()
    }

    var activeBadgePlacements: [WindowBadgePlacement] {
        badgeController.activePlacements
    }

    func badgeNumber(for windowID: Int) -> Int? {
        badgeController.badgeNumber(for: windowID)
    }

    /// Publishing identical values would rebuild the menu on every poll tick, which closes it
    /// while the user is reading. State therefore only changes when it really changes.
    private func updatePhase(_ newPhase: Phase) {
        if phase != newPhase { phase = newPhase }
    }

    private func updateWindowCount(_ value: Int) {
        if terminalWindowCount != value { terminalWindowCount = value }
    }

    private func updateAutomationAuthorized(_ value: Bool) {
        if automationAuthorized != value { automationAuthorized = value }
    }

    private func updateAlignmentState(_ aligned: Bool) {
        if isLayoutAligned != aligned { isLayoutAligned = aligned }
    }

    func start() {
        guard !started else { return }
        started = true
        observeMenuTracking()
        observeEnvironmentChanges()
        startPolling()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.showDashboard()
        }
    }

    func openAutomationSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Automation"
        ]
        for value in candidates {
            if let url = URL(string: value), NSWorkspace.shared.open(url) { return }
        }
        updatePhase(.error("无法打开自动化设置，请在系统设置中打开隐私与安全性 → 自动化"))
    }

    func showDashboard() {
        dashboardRequested = true
        lastWindowServerCandidateIDs = nil
        resetAlignmentBaseline()
        targetScreen = screenUnderPointer() ?? NSScreen.main

        if let terminal = terminalApplication() {
            let wasHidden = terminal.isHidden
            // unhide() returns false when the app is already visible. That is
            // a no-op, not a connection failure; hotkeys must still re-tile it.
            if wasHidden && !terminal.unhide() {
                updatePhase(.error("无法显示 Terminal"))
                return
            }
            let activated = terminal.activate(options: [.activateAllWindows])
            guard activated || terminal.isActive else {
                updatePhase(.error("无法激活 Terminal"))
                return
            }
            isTerminalCurrentlyActive = true
            updatePhase(.visible)
            scheduleTilePasses(afterUnhide: wasHidden)
        } else {
            launchTerminal()
        }
    }

    @discardableResult
    func rotateVisibleOrderClockwise() -> Bool {
        guard let snapshot = readWindowServerSnapshot(),
              let liveWindows = readTerminalWindowStates() else { return false }
        let allLiveIDs = liveWindows.map(\.id)
        guard snapshot.candidateIDs.isSubset(of: Set(allLiveIDs)) else { return false }

        let targetIDs = targetWindowIDs(
            from: liveWindows,
            onScreenIDs: snapshot.onScreenIDs,
            restoreMinimized: false
        )
        let currentOrder = stableWindowOrder(targetIDs: targetIDs, allLiveIDs: allLiveIDs)
        guard currentOrder.count > 1 else { return false }

        let rotatedTarget = GridLayout.advancedClockwise(currentOrder)
        let targetSet = Set(targetIDs)
        var rotatedIndex = 0
        orderedWindowIDs = orderedWindowIDs.map { id in
            guard targetSet.contains(id) else { return id }
            defer { rotatedIndex += 1 }
            return rotatedTarget[rotatedIndex]
        }
        lastTiledWindowIDs = []
        resetAlignmentBaseline()
        return true
    }

    func advanceDashboard() {
        if dashboardRequested,
           let terminal = terminalApplication(),
           !terminal.isHidden,
           terminal.isActive {
            _ = rotateVisibleOrderClockwise()
        }
        showDashboard()
    }

    func hideDashboardIfVisible() {
        guard dashboardRequested, terminalApplication()?.isHidden == false else { return }
        hideDashboard(activateManager: false)
    }

    func hideDashboard(activateManager: Bool = true) {
        dashboardRequested = false
        tilePassGeneration &+= 1
        isTerminalCurrentlyActive = false
        badgeController.clearVisibleBadges()
        resetAlignmentBaseline()
        if let terminal = terminalApplication(), !terminal.isHidden && !terminal.hide() {
            updatePhase(.error("无法隐藏 Terminal"))
            return
        }

        updatePhase(terminalApplication() == nil ? .terminalNotRunning : .hidden)

        if activateManager {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func toggleDashboard() {
        if dashboardRequested, terminalApplication()?.isHidden == false {
            hideDashboard()
        } else {
            showDashboard()
        }
    }

    func openAgentContinueWindows(_ agents: [ContinueAgent], scriptPath: String, resultDirectory: String) -> [String] {
        var failures: [String] = []
        var openedWindowIDs: [ContinueAgent: Int] = [:]
        for agent in agents {
            let command = agent.continueCommand(scriptPath: scriptPath, resultDirectory: resultDirectory)
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            // Always create a dedicated window; never send input into a user's active Agent session.
            // `do script` without a target creates a new front window; its id lets us close exactly
            // that window later instead of touching any user window.
            let source = """
            tell application id "com.apple.Terminal"
                do script "\(command)"
                return id of front window
            end tell
            """
            guard let result = executeAppleScript(source), result.descriptorType == typeSInt32,
                  result.int32Value > 0 else {
                failures.append("\(agent.rawValue)：无法打开激活窗口")
                continue
            }
            openedWindowIDs[agent] = Int(result.int32Value)
        }
        // One batch per continue round; the previous batch is closed when its own round finishes.
        continueWindowIDs = openedWindowIDs
        return failures
    }

    /// Closes only the dedicated windows opened by the most recent continue round and leaves every
    /// other Terminal window untouched. Windows the user already closed are skipped instead of
    /// raising an automation error.
    func closeAgentContinueWindows() {
        let windowIDs = Array(continueWindowIDs.values)
        continueWindowIDs = [:]
        closeAgentContinueWindows(windowIDs)
    }

    func closeAgentContinueWindow(_ agent: ContinueAgent) {
        guard let windowID = continueWindowIDs.removeValue(forKey: agent) else { return }
        closeAgentContinueWindows([windowID])
    }

    private func closeAgentContinueWindows(_ windowIDs: [Int]) {
        guard !windowIDs.isEmpty else { return }
        let windowIDList = windowIDs.map(String.init).joined(separator: ", ")
        let source = """
        tell application id "com.apple.Terminal"
            repeat with currentID in {\(windowIDList)}
                if exists (first window whose id is currentID) then
                    close (first window whose id is currentID)
                end if
            end repeat
        end tell
        """
        _ = executeAppleScript(source)
    }

    func prepareForTermination() {
        stopPolling()
        badgeController.resetAll()
    }

    private func startPolling() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: pollInterval, target: self, selector: #selector(pollTerminalState), userInfo: nil, repeats: true)
        // Default mode, not .common: menu tracking uses event-tracking mode, and we must not
        // mutate published state while the user has the menu open.
        RunLoop.main.add(timer, forMode: .default)
        pollTimer = timer
    }

    /// Polling stops entirely while a menu is being tracked, so nothing invalidates the menu
    /// the user is reading. Window changes made during that time are picked up on resume.
    private func observeMenuTracking() {
        let center = NotificationCenter.default
        menuTrackingObservers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in TerminalManager.shared.stopPolling() }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in TerminalManager.shared.resumePolling() }
            }
        ]
    }

    private func observeEnvironmentChanges() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSApplication.didChangeScreenParametersNotification,
            NSScroller.preferredScrollerStyleDidChangeNotification
        ]
        environmentObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    TerminalManager.shared.noteEnvironmentGeometryChanged()
                }
            }
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        let appSwitchNames: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification
        ]
        workspaceObservers = appSwitchNames.map { name in
            wsCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    let manager = TerminalManager.shared
                    guard manager.pollTimer != nil else { return }
                    manager.workspacePollGeneration &+= 1
                    let generation = manager.workspacePollGeneration
                    manager.pollTerminalState()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        guard manager.pollTimer != nil,
                              manager.workspacePollGeneration == generation else { return }
                        manager.pollTerminalState()
                    }
                }
            }
        }
    }

    func noteEnvironmentGeometryChanged() {
        needsEnvironmentRetile = true
        settledTiledBounds = [:]
        lastAttemptedDriftSignature = nil
        consecutiveUnchangedDriftAttempts = 0
        if pollTimer != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self, self.pollTimer != nil else { return }
                self.pollTerminalState()
            }
        }
    }

    private func resetAlignmentBaseline() {
        expectedPackedBounds = [:]
        settledTiledBounds = [:]
        lastAttemptedDriftSignature = nil
        consecutiveUnchangedDriftAttempts = 0
        lastIncompleteSnapshotSignature = nil
        consecutiveIncompleteSnapshotCount = 0
        updateAlignmentState(true)
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func resumePolling() {
        guard pollTimer == nil else { return }
        lastWindowServerCandidateIDs = nil
        lastIncompleteSnapshotSignature = nil
        consecutiveIncompleteSnapshotCount = 0
        startPolling()
    }

    @objc func pollTerminalState() {
        if let terminalProcessSnapshot {
            if let state = terminalProcessSnapshot() {
                if state.pid > 0 { lastKnownTerminalPID = state.pid }
                pollTerminalWindows(isHidden: state.isHidden, isActive: state.isActive)
            } else if lastKnownTerminalPID > 0, isProcessAlive(lastKnownTerminalPID) {
                logger.debug("Skipping transient empty NSRunningApplication lookup for live Terminal pid")
                return
            } else {
                handleTerminalProcessTerminated()
            }
            return
        }

        guard let terminal = terminalApplication() else {
            if lastKnownTerminalPID > 0, isProcessAlive(lastKnownTerminalPID) {
                logger.debug("Skipping transient empty NSRunningApplication lookup for live Terminal pid")
                return
            }
            handleTerminalProcessTerminated()
            return
        }

        lastKnownTerminalPID = terminal.processIdentifier
        pollTerminalWindows(isHidden: terminal.isHidden, isActive: terminal.isActive)
    }

    private func handleTerminalProcessTerminated() {
        lastKnownTerminalPID = 0
        tilePassGeneration &+= 1
        updateWindowCount(0)
        lastTiledWindowIDs = []
        lastWindowServerCandidateIDs = nil
        lastTiledScreenFrame = nil
        lastIncompleteSnapshotSignature = nil
        consecutiveIncompleteSnapshotCount = 0
        isTerminalCurrentlyActive = false
        resetAlignmentBaseline()
        badgeController.resetAll()
        if dashboardRequested { updatePhase(.terminalNotRunning) }
    }

    private func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if let processAlive {
            return processAlive(pid)
        }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    func pollTerminalWindows(isHidden: Bool, isActive: Bool) {
        isTerminalCurrentlyActive = !isHidden && isActive

        if isHidden {
            dashboardRequested = false
            tilePassGeneration &+= 1
            badgeController.clearVisibleBadges()
            resetAlignmentBaseline()
            updatePhase(.hidden)
            return
        }

        // Dock, Command-Tab and a normal new-window action can reveal Terminal without
        // showDashboard(). Resume watching it without activating or forcing a re-tile.
        if isActive && !dashboardRequested {
            dashboardRequested = true
            lastWindowServerCandidateIDs = nil
            resetAlignmentBaseline()
            targetScreen = activeScreen()
            updatePhase(.visible)
        }

        guard dashboardRequested else {
            badgeController.clearVisibleBadges()
            return
        }

        guard let snapshot = readWindowServerSnapshot() else { return }

        let needsInitialLayout = lastTiledWindowIDs.isEmpty
            && !snapshot.candidateIDs.isEmpty
            && consecutiveIncompleteSnapshotCount < 3
        if snapshot.candidateIDs != lastWindowServerCandidateIDs || needsInitialLayout {
            needsEnvironmentRetile = false
            guard tileTerminalWindows(force: false, restoreMinimized: false) else {
                if pollTimer != nil, consecutiveIncompleteSnapshotCount <= 1 {
                    let generation = tilePassGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        guard let self, self.dashboardRequested, self.pollTimer != nil,
                              self.tilePassGeneration == generation else { return }
                        _ = self.tileTerminalWindows(force: false, restoreMinimized: false)
                    }
                }
                return
            }
            if pollTimer != nil {
                let generation = tilePassGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    guard let self, self.dashboardRequested, self.pollTimer != nil,
                          self.tilePassGeneration == generation else { return }
                    self.reconcileScheduledTilePass(restoreMinimized: false)
                }
            }
            return
        }

        refreshVisibleBadges(with: snapshot)
        evaluateAlignmentAndHealIfNeeded(snapshot: snapshot)
    }

    private func refreshVisibleBadges(with snapshot: WindowServerSnapshot) {
        guard dashboardRequested, !lastTiledWindowIDs.isEmpty else {
            badgeController.clearVisibleBadges()
            return
        }
        guard !snapshot.boundsByID.isEmpty else { return }
        let excluded = Set(continueWindowIDs.values)
        let visibleIDs = lastTiledWindowIDs.filter {
            snapshot.onScreenIDs.contains($0) && !excluded.contains($0)
        }
        let activeID = activeTerminalBadgeWindowID(from: snapshot, visibleWindowIDs: visibleIDs)
        badgeController.updateVisibleBadges(
            targetWindowIDs: visibleIDs,
            boundsByID: snapshot.boundsByID,
            obscuringBoundsByID: snapshot.obscuringBoundsByID,
            activeWindowID: activeID
        )
    }

    private func activeTerminalBadgeWindowID(
        from snapshot: WindowServerSnapshot,
        visibleWindowIDs: [Int]
    ) -> Int? {
        guard isTerminalCurrentlyActive,
              let frontmostID = snapshot.frontmostCandidateID,
              visibleWindowIDs.contains(frontmostID) else {
            return nil
        }
        return frontmostID
    }

    private func evaluateAlignmentAndHealIfNeeded(snapshot: WindowServerSnapshot) {
        guard dashboardRequested, !lastTiledWindowIDs.isEmpty else {
            updateAlignmentState(true)
            return
        }

        let currentScreenFrame = currentTargetVisibleFrame()
        let screenChanged: Bool
        if let currentScreenFrame, let lastTiledScreenFrame {
            screenChanged = !Self.framesMatch(currentScreenFrame, lastTiledScreenFrame, tolerance: 0.5)
        } else {
            screenChanged = false
        }

        if needsEnvironmentRetile || screenChanged {
            if isMouseButtonPressed() {
                needsEnvironmentRetile = true
                if lastTiledWindowIDs.count >= 2 { updateAlignmentState(false) }
                return
            }
            needsEnvironmentRetile = false
            if lastTiledWindowIDs.count >= 2 || screenChanged {
                settledTiledBounds = [:]
                if tileTerminalWindows(force: true, restoreMinimized: false),
                   let refreshed = readWindowServerSnapshot() {
                    refreshVisibleBadges(with: refreshed)
                }
            }
            return
        }

        guard lastTiledWindowIDs.count >= 2 else {
            updateAlignmentState(true)
            return
        }
        guard !snapshot.boundsByID.isEmpty, let screenFrame = currentScreenFrame else {
            updateAlignmentState(true)
            return
        }

        let count = lastTiledWindowIDs.count
        let actualFrames = lastTiledWindowIDs.compactMap { snapshot.boundsByID[$0] }
        guard actualFrames.count == count else { return }

        let slotFrames = GridLayout.clockwiseFrames(count: count, within: screenFrame, gap: 0)
            .map(accessibilityFrame(from:))
        guard slotFrames.count == count else { return }

        let settledComplete = lastTiledWindowIDs.allSatisfy { settledTiledBounds[$0] != nil }
        if !settledComplete {
            let allMatchExpected = lastTiledWindowIDs.enumerated().allSatisfy { index, id in
                let actual = actualFrames[index]
                if let packed = expectedPackedBounds[id] {
                    return Self.framesMatch(actual, packed, tolerance: 2.0)
                }
                return Self.matchesGridSlot(actual: actual, slot: slotFrames[index])
            }
            if allMatchExpected {
                for (id, actual) in zip(lastTiledWindowIDs, actualFrames) {
                    settledTiledBounds[id] = actual
                }
                consecutiveUnchangedDriftAttempts = 0
                lastAttemptedDriftSignature = nil
                updateAlignmentState(true)
                return
            }
            if Date().timeIntervalSince(lastLayoutWriteTime) < layoutSettleGraceInterval {
                return
            }
        } else {
            let staysSettled = lastTiledWindowIDs.enumerated().allSatisfy { index, id in
                guard let settled = settledTiledBounds[id] else { return false }
                let actual = actualFrames[index]
                let expectedOrigin = expectedPackedBounds[id]?.origin ?? slotFrames[index].origin
                return Self.framesMatch(actual, settled, tolerance: 1.5)
                    && abs(actual.minX - expectedOrigin.x) <= 2.0
                    && abs(actual.minY - expectedOrigin.y) <= 2.0
            }
            if staysSettled {
                consecutiveUnchangedDriftAttempts = 0
                lastAttemptedDriftSignature = nil
                updateAlignmentState(true)
                return
            }
        }

        updateAlignmentState(false)
        guard !isMouseButtonPressed() else { return }

        let signature = DriftSignature(
            windowIDs: lastTiledWindowIDs,
            actualFrames: actualFrames,
            screenFrame: screenFrame
        )
        if signature == lastAttemptedDriftSignature {
            consecutiveUnchangedDriftAttempts += 1
            if consecutiveUnchangedDriftAttempts >= 2 {
                // Window reached a physical Terminal cell/font-size limit that cannot fit closer;
                // lock current bounds to prevent endless AppleScript rewrites or alignment flip-flops.
                for (id, actual) in zip(lastTiledWindowIDs, actualFrames) {
                    settledTiledBounds[id] = actual
                    expectedPackedBounds[id] = actual
                }
                updateAlignmentState(true)
                return
            }
        } else {
            consecutiveUnchangedDriftAttempts = 0
            lastAttemptedDriftSignature = signature
        }

        settledTiledBounds = [:]
        if tileTerminalWindows(force: true, restoreMinimized: false),
           let refreshed = readWindowServerSnapshot() {
            refreshVisibleBadges(with: refreshed)
        }
    }

    private static func matchesGridSlot(actual: CGRect, slot: CGRect) -> Bool {
        let originAligned = abs(actual.minX - slot.minX) <= 2.0 && abs(actual.minY - slot.minY) <= 2.0
        // Terminal snaps window width/height downward to integer character cells; allow up to one
        // generous cell margin below the slot while rejecting legacy-scroller or tab-bar shrinkage
        // once a tighter baseline has been recorded, and rejecting overflow into neighbor tiles.
        let fitsWithinSlot = actual.width <= slot.width + 2.0 && actual.height <= slot.height + 2.0
        let fillsSlotReasonably = actual.width >= max(120, slot.width - 28.0)
            && actual.height >= max(80, slot.height - 36.0)
        return originAligned && fitsWithinSlot && fillsSlotReasonably
    }

    private static func framesMatch(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    private func isMouseButtonPressed() -> Bool {
        if let mouseButtonsPressed {
            return mouseButtonsPressed()
        }
        return NSEvent.pressedMouseButtons != 0
    }

    private func currentTargetVisibleFrame() -> CGRect? {
        if let visibleFrame {
            return visibleFrame()
        }
        return activeScreen()?.visibleFrame
    }

    private func launchTerminal() {
        let candidateURLs = [
            URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
            URL(fileURLWithPath: "/Applications/Utilities/Terminal.app")
        ]
        guard let appURL = candidateURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            updatePhase(.error("找不到系统 Terminal.app"))
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self, self.dashboardRequested else { return }
                if let error {
                    self.updatePhase(.error("无法启动 Terminal：\(error.localizedDescription)"))
                    return
                }
                guard let app else {
                    self.updatePhase(.error("Terminal 启动后无法显示"))
                    return
                }
                // Opening with activates=true normally returns an already-visible app.
                // As in showDashboard(), a redundant unhide is not a launch failure.
                if app.isHidden && !app.unhide() {
                    self.updatePhase(.error("Terminal 启动后无法显示"))
                    return
                }
                self.updatePhase(.visible)
                self.isTerminalCurrentlyActive = true
                self.scheduleTilePasses()
            }
        }
    }

    private func scheduleTilePasses(afterUnhide: Bool = false) {
        tilePassGeneration &+= 1
        let generation = tilePassGeneration
        lastTiledWindowIDs = []
        resetAlignmentBaseline()
        let passes: [(delay: TimeInterval, restoreMinimized: Bool)]
        if afterUnhide {
            passes = [(0.12, true), (0.35, false), (0.90, false)]
        } else {
            tileTerminalWindows(force: true, restoreMinimized: true)
            passes = [(0.25, false), (0.85, false)]
        }
        for pass in passes {
            DispatchQueue.main.asyncAfter(deadline: .now() + pass.delay) { [weak self] in
                guard let self, self.dashboardRequested, self.tilePassGeneration == generation else { return }
                if pass.restoreMinimized {
                    self.tileTerminalWindows(force: true, restoreMinimized: true)
                } else {
                    self.reconcileScheduledTilePass(restoreMinimized: false)
                }
            }
        }
    }

    func reconcileScheduledTilePass(restoreMinimized: Bool) {
        guard dashboardRequested, let snapshot = readWindowServerSnapshot() else { return }
        if snapshot.candidateIDs != lastWindowServerCandidateIDs || lastTiledWindowIDs.isEmpty {
            _ = tileTerminalWindows(force: true, restoreMinimized: restoreMinimized)
            return
        }
        if isCurrentSnapshotAlignedWithExpected(snapshot) {
            refreshVisibleBadges(with: snapshot)
            evaluateAlignmentAndHealIfNeeded(snapshot: snapshot)
            return
        }
        _ = tileTerminalWindows(force: true, restoreMinimized: restoreMinimized)
    }

    private func isCurrentSnapshotAlignedWithExpected(_ snapshot: WindowServerSnapshot) -> Bool {
        let count = lastTiledWindowIDs.count
        guard count > 0, let screenFrame = currentTargetVisibleFrame() else { return false }
        if let lastTiledScreenFrame, !Self.framesMatch(screenFrame, lastTiledScreenFrame, tolerance: 0.5) {
            return false
        }
        let actualFrames = lastTiledWindowIDs.compactMap { snapshot.boundsByID[$0] }
        guard actualFrames.count == count else { return false }
        if count == 1 {
            return true
        }
        let slotFrames = GridLayout.clockwiseFrames(count: count, within: screenFrame, gap: 0)
            .map(accessibilityFrame(from:))
        guard slotFrames.count == count else { return false }
        return lastTiledWindowIDs.enumerated().allSatisfy { index, id in
            let actual = actualFrames[index]
            if let packed = expectedPackedBounds[id] {
                return Self.framesMatch(actual, packed, tolerance: 2.0)
            }
            return Self.matchesGridSlot(actual: actual, slot: slotFrames[index])
        }
    }

    @discardableResult
    func tileTerminalWindows(force: Bool = true, restoreMinimized: Bool = true) -> Bool {
        guard let snapshot = readWindowServerSnapshot(),
              let liveWindows = readTerminalWindowStates() else { return false }

        let allLiveIDs = liveWindows.map(\.id)
        let allLiveSet = Set(allLiveIDs)
        // Terminal can briefly omit a still-visible window from its AppleScript list, and
        // auxiliary windows (alert sheets, Settings, Inspector) appear onscreen without tabs.
        // Wait briefly for materializing windows, then quiesce persistent non-tab windows
        // until WindowServer candidates change without shrinking the current layout.
        guard snapshot.candidateIDs.isSubset(of: allLiveSet) else {
            let signature = IncompleteSnapshotSignature(
                candidateIDs: snapshot.candidateIDs,
                liveIDs: allLiveSet
            )
            if signature == lastIncompleteSnapshotSignature {
                consecutiveIncompleteSnapshotCount += 1
            } else {
                lastIncompleteSnapshotSignature = signature
                consecutiveIncompleteSnapshotCount = 1
            }
            if consecutiveIncompleteSnapshotCount >= 3 {
                lastWindowServerCandidateIDs = snapshot.candidateIDs
            } else {
                lastWindowServerCandidateIDs = nil
            }
            return false
        }
        lastIncompleteSnapshotSignature = nil
        consecutiveIncompleteSnapshotCount = 0
        let targetIDs = targetWindowIDs(
            from: liveWindows,
            onScreenIDs: snapshot.onScreenIDs,
            restoreMinimized: restoreMinimized
        )
        let windowIDs = stableWindowOrder(targetIDs: targetIDs, allLiveIDs: allLiveIDs)
        badgeController.synchronizeIdentity(
            liveWindowIDs: orderedWindowIDs,
            excludedWindowIDs: Set(continueWindowIDs.values)
        )
        let count = windowIDs.count
        updateWindowCount(count)

        if !force && windowIDs == lastTiledWindowIDs {
            lastWindowServerCandidateIDs = snapshot.candidateIDs
            refreshVisibleBadges(with: snapshot)
            return false
        }
        guard count > 0 else {
            lastTiledWindowIDs = []
            lastWindowServerCandidateIDs = snapshot.candidateIDs
            lastTiledScreenFrame = nil
            resetAlignmentBaseline()
            badgeController.clearVisibleBadges()
            updatePhase(.visible)
            return false
        }
        guard let screenFrame = currentTargetVisibleFrame() else {
            updatePhase(.error("找不到可用显示器"))
            return false
        }

        if count == 1 {
            let accessibilityScreen = accessibilityFrame(from: screenFrame)
            let recenter = lastTiledWindowIDs.count > 1
            guard applySingleWindowDefaultSize(
                windowID: windowIDs[0],
                within: accessibilityScreen,
                recenter: recenter
            ) else {
                lastTiledWindowIDs = []
                lastWindowServerCandidateIDs = nil
                return false
            }
            lastTiledWindowIDs = windowIDs
            lastWindowServerCandidateIDs = snapshot.candidateIDs
            lastTiledScreenFrame = screenFrame
            lastLayoutWriteTime = Date()
            resetAlignmentBaseline()
            schedulePostLayoutBadgeSync(fallbackSnapshot: snapshot)
            updatePhase(.visible)
            return true
        }

        let accessibilityScreen = accessibilityFrame(from: screenFrame)
        let frames = GridLayout.clockwiseFrames(count: count, within: screenFrame, gap: 0)
            .map(accessibilityFrame(from:))
        guard frames.count == count else { return false }

        guard applyWindowLayout(windowIDs: windowIDs, frames: frames, within: accessibilityScreen) else {
            lastTiledWindowIDs = []
            lastWindowServerCandidateIDs = nil
            return false
        }
        lastTiledWindowIDs = windowIDs
        lastWindowServerCandidateIDs = snapshot.candidateIDs
        lastTiledScreenFrame = screenFrame
        lastLayoutWriteTime = Date()
        settledTiledBounds = [:]
        updateAlignmentState(true)
        let badgeFallbackFrames = windowIDs.enumerated().map { index, id in
            (id, expectedPackedBounds[id] ?? frames[index])
        }
        schedulePostLayoutBadgeSync(fallbackSnapshot: snapshot, fallbackFrames: badgeFallbackFrames)
        updatePhase(.visible)
        return true
    }

    private func schedulePostLayoutBadgeSync<S: Sequence>(
        fallbackSnapshot: WindowServerSnapshot,
        fallbackFrames: S? = Optional<[(Int, CGRect)]>.none
    ) where S.Element == (Int, CGRect) {
        if let latest = readWindowServerSnapshot(), !latest.boundsByID.isEmpty {
            refreshVisibleBadges(with: latest)
        } else if let fallbackFrames {
            var map = fallbackSnapshot.boundsByID
            for (id, frame) in fallbackFrames {
                map[id] = frame
            }
            let excluded = Set(continueWindowIDs.values)
            let visibleIDs = lastTiledWindowIDs.filter { !excluded.contains($0) }
            let activeID = activeTerminalBadgeWindowID(from: fallbackSnapshot, visibleWindowIDs: visibleIDs)
            badgeController.updateVisibleBadges(
                targetWindowIDs: visibleIDs,
                boundsByID: map,
                obscuringBoundsByID: fallbackSnapshot.obscuringBoundsByID,
                activeWindowID: activeID
            )
        }
        if pollTimer != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.dashboardRequested, let snapshot = self.readWindowServerSnapshot() else { return }
                self.refreshVisibleBadges(with: snapshot)
            }
        }
    }

    func applySingleWindowDefaultSize(windowID: Int, within screenBounds: CGRect, recenter: Bool = false) -> Bool {
        guard screenBounds.width > 0, screenBounds.height > 0 else { return false }
        let screenLeft = Int(screenBounds.minX.rounded())
        let screenTop = Int(screenBounds.minY.rounded())
        let screenRight = Int(screenBounds.maxX.rounded())
        let screenBottom = Int(screenBounds.maxY.rounded())
        let forceRecenter = recenter ? "true" : "false"

        let source = """
        set targetWindowIDs to {\(windowID)}
        set screenBounds to {\(screenLeft), \(screenTop), \(screenRight), \(screenBottom)}
        set forceRecenter to \(forceRecenter)
        tell application id "com.apple.Terminal"
            set defaultCols to number of columns of default settings
            set defaultRows to number of rows of default settings
            repeat with i from 1 to count of targetWindowIDs
                set currentID to item i of targetWindowIDs
                set currentWindow to first window whose id is currentID
                if (count of tabs of currentWindow) > 0 then
                    if miniaturized of currentWindow then
                        set miniaturized of currentWindow to false
                    end if
                    if not (visible of currentWindow) then
                        set visible of currentWindow to true
                    end if
                    set sizeChanged to false
                    if defaultCols > 0 and number of columns of selected tab of currentWindow is not defaultCols then
                        set number of columns of selected tab of currentWindow to defaultCols
                        set sizeChanged to true
                    end if
                    if defaultRows > 0 and number of rows of selected tab of currentWindow is not defaultRows then
                        set number of rows of selected tab of currentWindow to defaultRows
                        set sizeChanged to true
                    end if
                    set currentBounds to bounds of currentWindow
                    set curLeft to item 1 of currentBounds
                    set curTop to item 2 of currentBounds
                    set curRight to item 3 of currentBounds
                    set curBottom to item 4 of currentBounds
                    set winWidth to curRight - curLeft
                    set winHeight to curBottom - curTop
                    set screenLeft to item 1 of screenBounds
                    set screenTop to item 2 of screenBounds
                    set screenRight to item 3 of screenBounds
                    set screenBottom to item 4 of screenBounds
                    set screenWidth to screenRight - screenLeft
                    set screenHeight to screenBottom - screenTop
                    if winWidth > screenWidth then set winWidth to screenWidth
                    if winHeight > screenHeight then set winHeight to screenHeight
                    set centerX to curLeft + (winWidth div 2)
                    set centerY to curTop + (winHeight div 2)
                    set offTargetScreen to (centerX < screenLeft or centerX > screenRight or centerY < screenTop or centerY > screenBottom)
                    if forceRecenter or sizeChanged or offTargetScreen then
                        set newLeft to screenLeft + ((screenWidth - winWidth) div 2)
                        set newTop to screenTop + ((screenHeight - winHeight) div 2)
                        if newLeft < screenLeft then set newLeft to screenLeft
                        if newTop < screenTop then set newTop to screenTop
                        set bounds of currentWindow to {newLeft, newTop, newLeft + winWidth, newTop + winHeight}
                        set postResize to false
                        if defaultCols > 0 and number of columns of selected tab of currentWindow is not defaultCols then
                            set number of columns of selected tab of currentWindow to defaultCols
                            set postResize to true
                        end if
                        if defaultRows > 0 and number of rows of selected tab of currentWindow is not defaultRows then
                            set number of rows of selected tab of currentWindow to defaultRows
                            set postResize to true
                        end if
                        if postResize then
                            set currentBounds to bounds of currentWindow
                            set winWidth to (item 3 of currentBounds) - (item 1 of currentBounds)
                            set winHeight to (item 4 of currentBounds) - (item 2 of currentBounds)
                            if winWidth > screenWidth then set winWidth to screenWidth
                            if winHeight > screenHeight then set winHeight to screenHeight
                            set newLeft to screenLeft + ((screenWidth - winWidth) div 2)
                            set newTop to screenTop + ((screenHeight - winHeight) div 2)
                            if newLeft < screenLeft then set newLeft to screenLeft
                            if newTop < screenTop then set newTop to screenTop
                            set bounds of currentWindow to {newLeft, newTop, newLeft + winWidth, newTop + winHeight}
                        end if
                    end if
                else if visible of currentWindow then
                    set visible of currentWindow to false
                end if
            end repeat
        end tell
        return count of targetWindowIDs
        """

        return executeAppleScript(source) != nil
    }

    func applyWindowLayout(windowIDs: [Int], frames: [CGRect], within screenBounds: CGRect? = nil) -> Bool {
        guard let initialResult = executeWindowBoundsWrite(windowIDs: windowIDs, frames: frames) else {
            expectedPackedBounds = [:]
            return false
        }

        guard let screenBounds,
              let snappedFrames = Self.parseAppliedBounds(initialResult, expectedCount: windowIDs.count) else {
            expectedPackedBounds = [:]
            return true
        }

        let packedFrames = GridLayout.packTopLeftSnappedFrames(
            snapped: snappedFrames,
            slots: frames,
            within: screenBounds
        )
        let needsPackPass = zip(snappedFrames, packedFrames).contains { snapped, packed in
            !Self.framesMatch(snapped, packed, tolerance: 0.5)
        }

        if needsPackPass {
            guard let packedResult = executeWindowBoundsWrite(windowIDs: windowIDs, frames: packedFrames) else {
                expectedPackedBounds = [:]
                return false
            }
            let finalFrames = Self.parseAppliedBounds(packedResult, expectedCount: windowIDs.count) ?? packedFrames
            expectedPackedBounds = Dictionary(uniqueKeysWithValues: zip(windowIDs, finalFrames))
        } else {
            expectedPackedBounds = Dictionary(uniqueKeysWithValues: zip(windowIDs, snappedFrames))
        }
        return true
    }

    private func executeWindowBoundsWrite(windowIDs: [Int], frames: [CGRect]) -> NSAppleEventDescriptor? {
        let windowIDList = windowIDs.map(String.init).joined(separator: ", ")
        let boundsList = frames.map { frame in
            let left = Int(frame.minX.rounded())
            let top = Int(frame.minY.rounded())
            let right = Int(frame.maxX.rounded())
            let bottom = Int(frame.maxY.rounded())
            return "{\(left), \(top), \(right), \(bottom)}"
        }.joined(separator: ", ")

        let source = """
        set targetWindowIDs to {\(windowIDList)}
        set targetBounds to {\(boundsList)}
        set appliedBounds to {}
        tell application id "com.apple.Terminal"
            repeat with i from 1 to count of targetWindowIDs
                set currentID to item i of targetWindowIDs
                set currentWindow to first window whose id is currentID
                if (count of tabs of currentWindow) > 0 then
                    if miniaturized of currentWindow then
                        set miniaturized of currentWindow to false
                    end if
                    if not (visible of currentWindow) then
                        set visible of currentWindow to true
                    end if
                    set currentBounds to bounds of currentWindow
                    set desiredBounds to item i of targetBounds
                    if currentBounds is not desiredBounds then
                        set bounds of currentWindow to desiredBounds
                        set currentBounds to bounds of currentWindow
                    end if
                    set end of appliedBounds to currentBounds
                else if visible of currentWindow then
                    set visible of currentWindow to false
                end if
            end repeat
        end tell
        return appliedBounds
        """

        return executeAppleScript(source)
    }

    private static func parseAppliedBounds(_ descriptor: NSAppleEventDescriptor, expectedCount: Int) -> [CGRect]? {
        guard expectedCount > 0,
              descriptor.descriptorType == typeAEList,
              descriptor.numberOfItems == expectedCount else { return nil }
        var rects: [CGRect] = []
        rects.reserveCapacity(expectedCount)
        for index in 1...expectedCount {
            guard let item = descriptor.atIndex(index),
                  item.descriptorType == typeAEList,
                  item.numberOfItems >= 4,
                  let left = item.atIndex(1)?.int32Value,
                  let top = item.atIndex(2)?.int32Value,
                  let right = item.atIndex(3)?.int32Value,
                  let bottom = item.atIndex(4)?.int32Value,
                  right > left,
                  bottom > top else { return nil }
            rects.append(
                CGRect(
                    x: CGFloat(left),
                    y: CGFloat(top),
                    width: CGFloat(right - left),
                    height: CGFloat(bottom - top)
                )
            )
        }
        return rects
    }

    private func activeScreen() -> NSScreen? {
        if let targetScreen, NSScreen.screens.contains(targetScreen) {
            return targetScreen
        }
        targetScreen = screenUnderPointer() ?? NSScreen.main
        return targetScreen
    }

    private func readWindowServerSnapshot() -> WindowServerSnapshot? {
        if let windowServerDetails {
            return windowServerDetails()
        }
        if let windowServerSnapshot {
            guard let ids = windowServerSnapshot() else { return nil }
            return WindowServerSnapshot(candidateIDs: ids, onScreenIDs: ids)
        }
        guard let terminal = terminalApplication() else {
            updatePhase(.terminalNotRunning)
            updateWindowCount(0)
            return nil
        }
        return windowServerSnapshot(pid: terminal.processIdentifier)
    }

    private func windowServerSnapshot(pid: pid_t) -> WindowServerSnapshot? {
        guard let windows = CGWindowListCopyWindowInfo(
            // Hidden Terminal utility windows are not part of the AppleScript window list.
            // Live minimized/offscreen windows are filtered against onScreenIDs before tiling.
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        var candidateIDs = Set<Int>()
        var onScreenIDs = Set<Int>()
        var boundsByID: [Int: CGRect] = [:]
        var obscuringBoundsByID: [Int: [CGRect]] = [:]
        var higherNormalWindowRects: [CGRect] = []
        var frontmostCandidateID: Int?

        for window in windows {
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  let ownerPID = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID != ownPID,
                  let windowNumber = (window[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let x = (bounds["X"] as? NSNumber)?.doubleValue,
                  let y = (bounds["Y"] as? NSNumber)?.doubleValue,
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue,
                  width > 0,
                  height > 0 else { continue }

            let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }

            let rect = CGRect(
                x: x.rounded(),
                y: y.rounded(),
                width: width.rounded(),
                height: height.rounded()
            )

            if ownerPID == pid {
                obscuringBoundsByID[windowNumber] = higherNormalWindowRects
                boundsByID[windowNumber] = rect
                onScreenIDs.insert(windowNumber)
                if width >= 290, height >= 145 {
                    candidateIDs.insert(windowNumber)
                    if frontmostCandidateID == nil {
                        frontmostCandidateID = windowNumber
                    }
                }
            }

            if width >= 40, height >= 40 {
                higherNormalWindowRects.append(rect)
            }
        }
        return WindowServerSnapshot(
            candidateIDs: candidateIDs,
            onScreenIDs: onScreenIDs,
            boundsByID: boundsByID,
            obscuringBoundsByID: obscuringBoundsByID,
            frontmostCandidateID: frontmostCandidateID
        )
    }

    func readTerminalWindowIDs() -> [Int]? {
        readTerminalWindowStates()?.map(\.id)
    }

    private static let windowSnapshotScriptSource = """
    set liveWindowIDs to {}
    tell application id "com.apple.Terminal"
        repeat with currentWindow in windows
            try
                set currentID to id of currentWindow
                if class of currentID is integer then
                    if currentID > 0 then
                        try
                            if (count of tabs of currentWindow) > 0 then
                                set end of liveWindowIDs to {currentID, visible of currentWindow, miniaturized of currentWindow}
                            else if visible of currentWindow then
                                set visible of currentWindow to false
                            end if
                        on error tabErrorMessage number tabErrorNumber
                            if tabErrorNumber is -1743 then error tabErrorMessage number tabErrorNumber
                        end try
                    end if
                end if
            on error messageText number errorNumber
                if errorNumber is not -1728 and errorNumber is not -1719 then error messageText number errorNumber
            end try
        end repeat
    end tell
    return liveWindowIDs
    """

    func readTerminalWindowStates() -> [TerminalWindowState]? {
        // Terminal retains closed windows with no tabs, stale references with no ID, and
        // auxiliary windows (alert sheets, Settings, Inspector) without a tabs property.
        // Read IDs first so stale references skip cleanly, and guard tab queries separately.
        guard let result = executeAppleScript(
            Self.windowSnapshotScriptSource,
            useCachedSnapshotScript: true
        ) else { return nil }
        guard result.numberOfItems > 0 else { return [] }
        // Terminal lists windows that are still materializing; their id comes back as
        // `missing value` and would otherwise occupy a tile that no window can fill.
        return (1...result.numberOfItems).compactMap { index in
            guard let item = result.atIndex(index) else { return nil }
            if item.descriptorType == typeAEList,
               item.numberOfItems >= 3,
               let idDescriptor = item.atIndex(1),
               idDescriptor.descriptorType == typeSInt32 {
                let id = Int(idDescriptor.int32Value)
                guard id > 0 else { return nil }
                let visible = item.atIndex(2)?.booleanValue ?? true
                let miniaturized = item.atIndex(3)?.booleanValue ?? false
                return TerminalWindowState(id: id, visible: visible, miniaturized: miniaturized)
            }
            if item.descriptorType == typeSInt32 {
                let id = Int(item.int32Value)
                guard id > 0 else { return nil }
                return TerminalWindowState(id: id, visible: true, miniaturized: false)
            }
            return nil
        }
    }

    private func targetWindowIDs(
        from liveWindows: [TerminalWindowState],
        onScreenIDs: Set<Int>,
        restoreMinimized: Bool
    ) -> [Int] {
        liveWindows.compactMap { window in
            if restoreMinimized {
                // Exclude visible, unminimized windows absent from WindowServer's onscreen list
                // (ghost restored windows, native fullscreen windows, and windows on other Spaces).
                guard onScreenIDs.contains(window.id) || window.miniaturized || !window.visible else {
                    return nil
                }
                return window.id
            }
            guard onScreenIDs.contains(window.id) && !window.miniaturized else {
                return nil
            }
            return window.id
        }
    }

    private func stableWindowOrder(targetIDs: [Int], allLiveIDs: [Int]) -> [Int] {
        let liveSet = Set(allLiveIDs)
        let survivingAll = orderedWindowIDs.filter { liveSet.contains($0) }
        let survivingSet = Set(survivingAll)
        let addedAll = allLiveIDs.filter { !survivingSet.contains($0) }.sorted()
        orderedWindowIDs = survivingAll.isEmpty && orderedWindowIDs.isEmpty
            ? allLiveIDs.sorted()
            : survivingAll + addedAll
        let targetSet = Set(targetIDs)
        return orderedWindowIDs.filter { targetSet.contains($0) }
    }

    private func executeAppleScript(_ source: String, useCachedSnapshotScript: Bool = false) -> NSAppleEventDescriptor? {
        var errorInfo: NSDictionary?
        let result: NSAppleEventDescriptor
        logger.debug("Executing Terminal automation script")
        if let scriptExecutor {
            (result, errorInfo) = scriptExecutor(source)
        } else if useCachedSnapshotScript {
            let script: NSAppleScript
            if let existing = cachedSnapshotScript {
                script = existing
            } else {
                guard let compiled = NSAppleScript(source: source) else {
                    updatePhase(.error("无法创建 Terminal 自动化脚本"))
                    return nil
                }
                var compileError: NSDictionary?
                _ = compiled.compileAndReturnError(&compileError)
                cachedSnapshotScript = compiled
                script = compiled
            }
            result = script.executeAndReturnError(&errorInfo)
        } else {
            guard let script = NSAppleScript(source: source) else {
                updatePhase(.error("无法创建 Terminal 自动化脚本"))
                return nil
            }
            result = script.executeAndReturnError(&errorInfo)
        }
        guard errorInfo == nil else {
            let number = (errorInfo?[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
            let message = (errorInfo?[NSAppleScript.errorMessage] as? String) ?? "未知自动化错误"
            if number == -1743 {
                updateAutomationAuthorized(false)
                logger.error("Terminal automation permission denied")
                updatePhase(.needsAutomationPermission)
            } else {
                logger.error("Terminal automation failed: \(message, privacy: .public)")
                updatePhase(.error("Terminal 自动化失败：\(message)"))
            }
            return nil
        }

        updateAutomationAuthorized(true)
        logger.debug("Terminal automation script completed")
        return result
    }

    private func terminalApplication() -> NSRunningApplication? {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: terminalBundleIdentifier)
            .first(where: { !$0.isTerminated }) {
            lastKnownTerminalPID = running.processIdentifier
            return running
        }
        if lastKnownTerminalPID > 0,
           let byPID = NSRunningApplication(processIdentifier: lastKnownTerminalPID),
           byPID.bundleIdentifier == terminalBundleIdentifier,
           !byPID.isTerminated {
            return byPID
        }
        return nil
    }

    private func accessibilityFrame(from cocoaFrame: CGRect) -> CGRect {
        let maxY = primaryScreenMaxY?() ?? NSScreen.screens.first?.frame.maxY
        guard let maxY else { return cocoaFrame }
        return CGRect(
            x: cocoaFrame.minX,
            y: maxY - cocoaFrame.maxY,
            width: cocoaFrame.width,
            height: cocoaFrame.height
        )
    }

    private func screenUnderPointer() -> NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(pointer) })
    }
}
