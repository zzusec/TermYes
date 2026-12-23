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

    struct DisplayGeometry: Equatable {
        let fullFrame: CGRect
        let visibleFrame: CGRect
        let safeTopInset: CGFloat

        init(fullFrame: CGRect, visibleFrame: CGRect, safeTopInset: CGFloat = 0) {
            self.fullFrame = fullFrame
            self.visibleFrame = visibleFrame
            self.safeTopInset = max(0, safeTopInset)
        }
    }

    struct WindowServerSnapshot: Equatable {
        let candidateIDs: Set<Int>
        let onScreenIDs: Set<Int>
        let fullScreenIDs: Set<Int>
        let boundsByID: [Int: CGRect]
        let obscuringBoundsByID: [Int: [CGRect]]
        let frontmostCandidateID: Int?

        var nonFullScreenCandidateIDs: Set<Int> {
            candidateIDs.subtracting(fullScreenIDs)
        }

        init(
            candidateIDs: Set<Int>,
            onScreenIDs: Set<Int>? = nil,
            fullScreenIDs: Set<Int> = [],
            boundsByID: [Int: CGRect] = [:],
            obscuringBoundsByID: [Int: [CGRect]] = [:],
            frontmostCandidateID: Int? = nil
        ) {
            self.candidateIDs = candidateIDs
            self.onScreenIDs = onScreenIDs ?? candidateIDs
            self.fullScreenIDs = fullScreenIDs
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
    private var lastWindowServerFullScreenIDs: Set<Int> = []
    private var trackedFullScreenWindowIDs: Set<Int> = []
    private var deferredSpaceCandidateIDs: Set<Int>?
    private var lastSpaceChangeTime: Date = .distantPast
    private var spaceTransitionWakeupGeneration: UInt64 = 0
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
    private var pendingScreenChangeFrame: CGRect?
    private var pendingScreenChangeSince: Date = .distantPast
    private var screenChangeWakeupGeneration: UInt64 = 0
    private var orderedWindowIDs: [Int] = []
    private var lastReportedLiveWindowIDs: [Int] = []
    private var monitoredBadgeWindowIDs: Set<Int> = []
    var onWindowMembershipChanged: (() -> Void)?
    private var targetDisplayID: CGDirectDisplayID?
    private var started = false
    private var dashboardRequested = false
    private var isTerminalCurrentlyActive = false

    private let badgeController: WindowBadgeController
    private let layoutSettleGraceInterval: TimeInterval
    private let spaceTransitionGraceInterval: TimeInterval
    private let screenChangeDebounceInterval: TimeInterval
    private let scriptExecutor: ((String) -> (NSAppleEventDescriptor, NSDictionary?))?
    private let windowServerSnapshot: (() -> Set<Int>?)?
    private let windowServerDetails: (() -> WindowServerSnapshot?)?
    private let visibleFrame: (() -> CGRect?)?
    private let fullDisplayFrame: (() -> CGRect?)?
    private let primaryScreenMaxY: (() -> CGFloat?)?
    private let mouseButtonsPressed: (() -> Bool)?
    private let terminalProcessSnapshot: (() -> (pid: pid_t, isHidden: Bool, isActive: Bool)?)?
    private let processAlive: ((pid_t) -> Bool)?
    private let nowProvider: (() -> Date)?

    init(
        scriptExecutor: ((String) -> (NSAppleEventDescriptor, NSDictionary?))? = nil,
        windowServerSnapshot: (() -> Set<Int>?)? = nil,
        windowServerDetails: (() -> WindowServerSnapshot?)? = nil,
        visibleFrame: (() -> CGRect?)? = nil,
        fullDisplayFrame: (() -> CGRect?)? = nil,
        primaryScreenMaxY: (() -> CGFloat?)? = nil,
        mouseButtonsPressed: (() -> Bool)? = nil,
        terminalProcessSnapshot: (() -> (pid: pid_t, isHidden: Bool, isActive: Bool)?)? = nil,
        processAlive: ((pid_t) -> Bool)? = nil,
        nowProvider: (() -> Date)? = nil,
        layoutSettleGraceInterval: TimeInterval? = nil,
        spaceTransitionGraceInterval: TimeInterval? = nil,
        screenChangeDebounceInterval: TimeInterval? = nil,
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
        self.fullDisplayFrame = fullDisplayFrame
        self.primaryScreenMaxY = primaryScreenMaxY
        self.mouseButtonsPressed = mouseButtonsPressed
        self.terminalProcessSnapshot = terminalProcessSnapshot
        self.processAlive = processAlive
        self.nowProvider = nowProvider
        self.layoutSettleGraceInterval = layoutSettleGraceInterval ?? (isInjectedTestInstance ? 0 : 0.24)
        self.spaceTransitionGraceInterval = spaceTransitionGraceInterval ?? (isInjectedTestInstance ? 0 : 0.70)
        self.screenChangeDebounceInterval = screenChangeDebounceInterval ?? (isInjectedTestInstance ? 0 : 0.35)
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
        lastWindowServerFullScreenIDs = []
        deferredSpaceCandidateIDs = nil
        resetAlignmentBaseline()
        selectTargetScreenUnderPointer()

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
            fullScreenIDs: snapshot.fullScreenIDs,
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
        environmentObservers = [
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    TerminalManager.shared.noteScreenParametersChanged()
                }
            },
            center.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    TerminalManager.shared.noteEnvironmentGeometryChanged()
                }
            }
        ]
        let wsCenter = NSWorkspace.shared.notificationCenter
        let appSwitchNames: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification
        ]
        var wsTokens = appSwitchNames.map { name in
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
        wsTokens.append(
            wsCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    TerminalManager.shared.noteActiveSpaceChanged()
                }
            }
        )
        workspaceObservers = wsTokens
    }

    func noteActiveSpaceChanged() {
        lastSpaceChangeTime = currentTime()
        deferredSpaceCandidateIDs = nil
        selectTargetScreenUnderPointer()
        if dashboardRequested, let snapshot = readWindowServerSnapshot(),
           !snapshot.onScreenIDs.isSuperset(of: lastTiledWindowIDs) {
            badgeController.clearVisibleBadges()
        }
        scheduleSpaceTransitionWakeup()
    }

    private func currentTime() -> Date {
        nowProvider?() ?? Date()
    }

    private func isWithinSpaceTransitionGrace() -> Bool {
        guard spaceTransitionGraceInterval > 0 else { return false }
        return currentTime().timeIntervalSince(lastSpaceChangeTime) < spaceTransitionGraceInterval
    }

    private func scheduleSpaceTransitionWakeup() {
        guard pollTimer != nil, spaceTransitionGraceInterval > 0 else { return }
        spaceTransitionWakeupGeneration &+= 1
        let generation = spaceTransitionWakeupGeneration
        let remaining = max(0.05, spaceTransitionGraceInterval - currentTime().timeIntervalSince(lastSpaceChangeTime) + 0.03)
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
            guard let self, self.dashboardRequested, self.pollTimer != nil,
                  self.spaceTransitionWakeupGeneration == generation else { return }
            self.pollTerminalState()
        }
    }

    func noteScreenParametersChanged() {
        // Screen parameter notifications also fire for color-profile, True Tone, HDR, and
        // transient Dock icon animations without a lasting visibleFrame change. Wake polling
        // so evaluateAlignmentAndHealIfNeeded() can inspect live NSScreen.screens and debounce
        // real visibleFrame updates instead of blindly forcing a retile.
        scheduleScreenChangeWakeup()
    }

    private func scheduleScreenChangeWakeup() {
        guard pollTimer != nil else { return }
        screenChangeWakeupGeneration &+= 1
        let generation = screenChangeWakeupGeneration
        let delay: TimeInterval
        if screenChangeDebounceInterval > 0 {
            let elapsed = currentTime().timeIntervalSince(pendingScreenChangeSince)
            delay = max(0.08, screenChangeDebounceInterval - elapsed + 0.03)
        } else {
            delay = 0.08
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.pollTimer != nil,
                  self.screenChangeWakeupGeneration == generation else { return }
            self.pollTerminalState()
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
        pendingScreenChangeFrame = nil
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
        lastWindowServerFullScreenIDs = []
        deferredSpaceCandidateIDs = nil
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
        lastWindowServerFullScreenIDs = []
        trackedFullScreenWindowIDs = []
        deferredSpaceCandidateIDs = nil
        lastTiledScreenFrame = nil
        lastIncompleteSnapshotSignature = nil
        consecutiveIncompleteSnapshotCount = 0
        isTerminalCurrentlyActive = false
        resetAlignmentBaseline()
        badgeController.resetAll()
        if !lastReportedLiveWindowIDs.isEmpty {
            lastReportedLiveWindowIDs = []
            onWindowMembershipChanged?()
        }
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
            lastWindowServerFullScreenIDs = []
            deferredSpaceCandidateIDs = nil
            resetAlignmentBaseline()
            _ = activeScreen()
            updatePhase(.visible)
        }

        guard dashboardRequested else {
            badgeController.clearVisibleBadges()
            return
        }

        guard let snapshot = readWindowServerSnapshot() else { return }

        if isWithinSpaceTransitionGrace() {
            if !snapshot.onScreenIDs.isSuperset(of: lastTiledWindowIDs) {
                badgeController.clearVisibleBadges()
            }
            scheduleSpaceTransitionWakeup()
            return
        }

        let nonFullScreenCandidates = snapshot.nonFullScreenCandidateIDs
        let needsInitialLayout = lastTiledWindowIDs.isEmpty
            && !nonFullScreenCandidates.isEmpty
            && consecutiveIncompleteSnapshotCount < 3
        let candidatesChanged = snapshot.candidateIDs != lastWindowServerCandidateIDs
            || snapshot.fullScreenIDs != lastWindowServerFullScreenIDs
        if candidatesChanged || needsInitialLayout {
            needsEnvironmentRetile = false
            guard tileTerminalWindows(force: false, restoreMinimized: false) else {
                if pollTimer != nil, consecutiveIncompleteSnapshotCount == 1 {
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
            activeWindowID: activeID,
            monitoredWindowIDs: monitoredBadgeWindowIDs
        )
    }

    func setMonitoredWindowIDs(_ windowIDs: Set<Int>) {
        guard monitoredBadgeWindowIDs != windowIDs else { return }
        monitoredBadgeWindowIDs = windowIDs
        if dashboardRequested, let snapshot = readWindowServerSnapshot() {
            refreshVisibleBadges(with: snapshot)
        }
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

        if screenChanged, let currentScreenFrame {
            if isMouseButtonPressed() {
                if lastTiledWindowIDs.count >= 2 { updateAlignmentState(false) }
                return
            }
            if screenChangeDebounceInterval > 0 {
                let now = currentTime()
                if let pending = pendingScreenChangeFrame,
                   Self.framesMatch(pending, currentScreenFrame, tolerance: 0.5) {
                    if now.timeIntervalSince(pendingScreenChangeSince) < screenChangeDebounceInterval {
                        scheduleScreenChangeWakeup()
                        return
                    }
                } else {
                    pendingScreenChangeFrame = currentScreenFrame
                    pendingScreenChangeSince = now
                    scheduleScreenChangeWakeup()
                    return
                }
            }
            pendingScreenChangeFrame = nil
            needsEnvironmentRetile = false
            settledTiledBounds = [:]
            if tileTerminalWindows(force: true, restoreMinimized: false),
               let refreshed = readWindowServerSnapshot() {
                refreshVisibleBadges(with: refreshed)
            }
            return
        }
        pendingScreenChangeFrame = nil

        if needsEnvironmentRetile {
            if isMouseButtonPressed() {
                needsEnvironmentRetile = true
                if lastTiledWindowIDs.count >= 2 { updateAlignmentState(false) }
                return
            }
            needsEnvironmentRetile = false
            if lastTiledWindowIDs.count >= 2 {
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
            if currentTime().timeIntervalSince(lastLayoutWriteTime) < layoutSettleGraceInterval {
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
        let canHealPositionDirectly = lastTiledWindowIDs.enumerated().allSatisfy { index, id in
            guard let expected = expectedPackedBounds[id] else { return false }
            let actual = actualFrames[index]
            return abs(actual.width - expected.width) <= 2.0
                && abs(actual.height - expected.height) <= 2.0
        }
        if canHealPositionDirectly {
            let targetFrames = lastTiledWindowIDs.compactMap { expectedPackedBounds[$0] }
            if targetFrames.count == lastTiledWindowIDs.count,
               healPackedPositionsDirectly(windowIDs: lastTiledWindowIDs, frames: targetFrames),
               let refreshed = readWindowServerSnapshot() {
                refreshVisibleBadges(with: refreshed)
            }
            return
        }
        if tileTerminalWindows(force: true, restoreMinimized: false),
           let refreshed = readWindowServerSnapshot() {
            refreshVisibleBadges(with: refreshed)
        }
    }

    private func healPackedPositionsDirectly(windowIDs: [Int], frames: [CGRect]) -> Bool {
        guard let result = executeWindowBoundsWrite(windowIDs: windowIDs, frames: frames) else {
            return false
        }
        if let applied = Self.parseAppliedBounds(result, expectedCount: windowIDs.count) {
            expectedPackedBounds = Dictionary(uniqueKeysWithValues: zip(windowIDs, applied))
        }
        lastLayoutWriteTime = currentTime()
        updateAlignmentState(true)
        return true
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

    private func currentTargetFullDisplayFrame() -> CGRect? {
        if let fullDisplayFrame {
            return fullDisplayFrame()
        }
        return activeScreen()?.frame
    }

    private func currentTargetSafeTopInset() -> CGFloat {
        if fullDisplayFrame != nil || visibleFrame != nil {
            return 0
        }
        return max(0, activeScreen()?.safeAreaInsets.top ?? 0)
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
        guard dashboardRequested, !isWithinSpaceTransitionGrace(),
              let snapshot = readWindowServerSnapshot() else { return }
        if snapshot.candidateIDs == lastWindowServerCandidateIDs,
           snapshot.fullScreenIDs == lastWindowServerFullScreenIDs,
           snapshot.nonFullScreenCandidateIDs.isEmpty,
           !restoreMinimized {
            badgeController.clearVisibleBadges()
            return
        }
        if snapshot.candidateIDs != lastWindowServerCandidateIDs
            || snapshot.fullScreenIDs != lastWindowServerFullScreenIDs
            || (lastTiledWindowIDs.isEmpty && !snapshot.nonFullScreenCandidateIDs.isEmpty) {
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
                lastWindowServerFullScreenIDs = snapshot.fullScreenIDs
            } else {
                lastWindowServerCandidateIDs = nil
                lastWindowServerFullScreenIDs = []
            }
            return false
        }
        lastIncompleteSnapshotSignature = nil
        consecutiveIncompleteSnapshotCount = 0
        let targetIDs = targetWindowIDs(
            from: liveWindows,
            onScreenIDs: snapshot.onScreenIDs,
            fullScreenIDs: snapshot.fullScreenIDs,
            restoreMinimized: restoreMinimized
        )
        let windowIDs = stableWindowOrder(targetIDs: targetIDs, allLiveIDs: allLiveIDs)
        badgeController.synchronizeIdentity(
            liveWindowIDs: orderedWindowIDs,
            excludedWindowIDs: Set(continueWindowIDs.values)
        )
        if orderedWindowIDs != lastReportedLiveWindowIDs {
            lastReportedLiveWindowIDs = orderedWindowIDs
            onWindowMembershipChanged?()
        }
        let count = windowIDs.count

        // Entering macOS native Full Screen moves one window onto its own Space before its animated
        // bounds reach display edges, leaving unminimized siblings alive on the original Space.
        // Defer passive single-window shrinkage once across the Space transition so fullscreen
        // animation can settle without sending a transient 120x30 SIGWINCH resize storm.
        if !force,
           spaceTransitionGraceInterval > 0,
           lastTiledWindowIDs.count >= 2,
           count == 1,
           snapshot.fullScreenIDs.isEmpty,
           deferredSpaceCandidateIDs != snapshot.candidateIDs {
            let liveStateByID = Dictionary(uniqueKeysWithValues: liveWindows.map { ($0.id, $0) })
            let hasUnminimizedOffSpaceSibling = lastTiledWindowIDs.contains { siblingID in
                guard siblingID != windowIDs[0],
                      !snapshot.onScreenIDs.contains(siblingID),
                      let state = liveStateByID[siblingID] else { return false }
                return state.visible && !state.miniaturized
            }
            if hasUnminimizedOffSpaceSibling {
                deferredSpaceCandidateIDs = snapshot.candidateIDs
                lastSpaceChangeTime = currentTime()
                badgeController.clearVisibleBadges()
                scheduleSpaceTransitionWakeup()
                return false
            }
        }
        deferredSpaceCandidateIDs = nil

        updateWindowCount(count)

        if !force && windowIDs == lastTiledWindowIDs {
            lastWindowServerCandidateIDs = snapshot.candidateIDs
            lastWindowServerFullScreenIDs = snapshot.fullScreenIDs
            refreshVisibleBadges(with: snapshot)
            return false
        }
        guard count > 0 else {
            lastTiledWindowIDs = []
            lastWindowServerCandidateIDs = snapshot.candidateIDs
            lastWindowServerFullScreenIDs = snapshot.fullScreenIDs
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
            let fullDisplayAccessibility = currentTargetFullDisplayFrame().map(accessibilityFrame(from:))
            let safeTopInset = currentTargetSafeTopInset()
            let recenter = lastTiledWindowIDs.count > 1
            guard applySingleWindowDefaultSize(
                windowID: windowIDs[0],
                within: accessibilityScreen,
                fullDisplayBounds: fullDisplayAccessibility,
                safeTopInset: safeTopInset,
                recenter: recenter
            ) else {
                lastTiledWindowIDs = []
                lastWindowServerCandidateIDs = nil
                lastWindowServerFullScreenIDs = []
                return false
            }
            lastTiledWindowIDs = windowIDs
            lastWindowServerCandidateIDs = snapshot.candidateIDs
            lastWindowServerFullScreenIDs = snapshot.fullScreenIDs
            lastTiledScreenFrame = screenFrame
            lastLayoutWriteTime = currentTime()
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
            lastWindowServerFullScreenIDs = []
            return false
        }
        lastTiledWindowIDs = windowIDs
        lastWindowServerCandidateIDs = snapshot.candidateIDs
        lastWindowServerFullScreenIDs = snapshot.fullScreenIDs
        lastTiledScreenFrame = screenFrame
        lastLayoutWriteTime = currentTime()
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

    func applySingleWindowDefaultSize(
        windowID: Int,
        within screenBounds: CGRect,
        fullDisplayBounds: CGRect? = nil,
        safeTopInset: CGFloat = 0,
        recenter: Bool = false
    ) -> Bool {
        guard screenBounds.width > 0, screenBounds.height > 0 else { return false }
        let screenLeft = Int(screenBounds.minX.rounded())
        let screenTop = Int(screenBounds.minY.rounded())
        let screenRight = Int(screenBounds.maxX.rounded())
        let screenBottom = Int(screenBounds.maxY.rounded())
        let forceRecenter = recenter ? "true" : "false"
        let hasFullDisplay = (fullDisplayBounds?.width ?? 0) > 0 && (fullDisplayBounds?.height ?? 0) > 0
        let hasFullDisplayLiteral = hasFullDisplay ? "true" : "false"
        let fullLeft = Int((fullDisplayBounds?.minX ?? 0).rounded())
        let fullTop = Int((fullDisplayBounds?.minY ?? 0).rounded())
        let fullRight = Int((fullDisplayBounds?.maxX ?? 0).rounded())
        let fullBottom = Int((fullDisplayBounds?.maxY ?? 0).rounded())
        let maxFullScreenTopOffset = Int((max(0, safeTopInset) + ( safeTopInset > 0 ? 6 : 2 )).rounded())

        let source = """
        set targetWindowIDs to {\(windowID)}
        set screenBounds to {\(screenLeft), \(screenTop), \(screenRight), \(screenBottom)}
        set hasFullDisplayBounds to \(hasFullDisplayLiteral)
        set fullDisplayBounds to {\(fullLeft), \(fullTop), \(fullRight), \(fullBottom)}
        set maxFullScreenTopOffset to \(maxFullScreenTopOffset)
        set forceRecenter to \(forceRecenter)
        tell application id "com.apple.Terminal"
            set defaultCols to number of columns of default settings
            set defaultRows to number of rows of default settings
            repeat with i from 1 to count of targetWindowIDs
                set currentID to item i of targetWindowIDs
                set currentWindow to first window whose id is currentID
                if (count of tabs of currentWindow) > 0 then
                    set initialBounds to bounds of currentWindow
                    set isFullScreenWindow to false
                    if hasFullDisplayBounds then
                        set initLeft to item 1 of initialBounds
                        set initTop to item 2 of initialBounds
                        set initRight to item 3 of initialBounds
                        set initBottom to item 4 of initialBounds
                        set fullLeft to item 1 of fullDisplayBounds
                        set fullTop to item 2 of fullDisplayBounds
                        set fullRight to item 3 of fullDisplayBounds
                        set fullBottom to item 4 of fullDisplayBounds
                        if initLeft ≤ fullLeft + 2 and initRight ≥ fullRight - 2 and initBottom ≥ fullBottom - 2 and initTop ≤ fullTop + maxFullScreenTopOffset then
                            set isFullScreenWindow to true
                        end if
                    end if
                    if not isFullScreenWindow then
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

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }

    private func selectTargetScreenUnderPointer() {
        let liveScreens = NSScreen.screens
        let selected = screenUnderPointer(in: liveScreens) ?? NSScreen.main ?? liveScreens.first
        targetDisplayID = selected.flatMap(Self.displayID(for:))
    }

    /// Always resolves the live NSScreen from NSScreen.screens by display ID instead of
    /// returning a retained NSScreen instance whose visibleFrame snapshot becomes stale
    /// when Dock height or display parameters change.
    private func activeScreen() -> NSScreen? {
        let liveScreens = NSScreen.screens
        if let targetDisplayID,
           let fresh = liveScreens.first(where: { Self.displayID(for: $0) == targetDisplayID }) {
            return fresh
        }
        let selected = screenUnderPointer(in: liveScreens) ?? NSScreen.main ?? liveScreens.first
        targetDisplayID = selected.flatMap(Self.displayID(for:))
        return selected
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

        let displays: [DisplayGeometry] = NSScreen.screens.map { screen in
            DisplayGeometry(
                fullFrame: accessibilityFrame(from: screen.frame),
                visibleFrame: accessibilityFrame(from: screen.visibleFrame),
                safeTopInset: screen.safeAreaInsets.top
            )
        }
        let fullScreenIDs = Self.detectFullScreenWindowIDs(
            candidateIDs: candidateIDs,
            boundsByID: boundsByID,
            displays: displays,
            previouslyFullScreenIDs: trackedFullScreenWindowIDs
        )
        trackedFullScreenWindowIDs.subtract(onScreenIDs)
        trackedFullScreenWindowIDs.formUnion(fullScreenIDs)

        return WindowServerSnapshot(
            candidateIDs: candidateIDs,
            onScreenIDs: onScreenIDs,
            fullScreenIDs: fullScreenIDs,
            boundsByID: boundsByID,
            obscuringBoundsByID: obscuringBoundsByID,
            frontmostCandidateID: frontmostCandidateID
        )
    }

    static func detectFullScreenWindowIDs(
        candidateIDs: Set<Int>,
        boundsByID: [Int: CGRect],
        displays: [DisplayGeometry],
        previouslyFullScreenIDs: Set<Int> = []
    ) -> Set<Int> {
        guard !candidateIDs.isEmpty, !displays.isEmpty else { return [] }

        var windowsByDisplay: [Int: [(id: Int, rect: CGRect)]] = [:]
        for id in candidateIDs {
            guard let rect = boundsByID[id] else { continue }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            if let index = displays.firstIndex(where: { $0.fullFrame.contains(center) }) {
                windowsByDisplay[index, default: []].append((id, rect))
            } else if let best = displays.enumerated().max(by: { lhs, rhs in
                let li = lhs.element.fullFrame.intersection(rect)
                let ri = rhs.element.fullFrame.intersection(rect)
                let lArea = li.isNull ? 0 : li.width * li.height
                let rArea = ri.isNull ? 0 : ri.width * ri.height
                return lArea < rArea
            }) {
                let intersection = best.element.fullFrame.intersection(rect)
                if !intersection.isNull, intersection.width > 0, intersection.height > 0 {
                    windowsByDisplay[best.offset, default: []].append((id, rect))
                }
            }
        }

        var fullScreenIDs = Set<Int>()
        for (displayIndex, group) in windowsByDisplay {
            guard !group.isEmpty else { continue }
            let display = displays[displayIndex]

            // Overlapping candidate windows on the same display live on a normal Desktop Space
            // (for example, one tiled window manually zoomed over its sibling), never a Full Screen Space.
            var hasOverlap = false
            if group.count >= 2 {
                outer: for i in 0..<group.count {
                    for j in (i + 1)..<group.count {
                        let intersection = group[i].rect.intersection(group[j].rect)
                        if !intersection.isNull && intersection.width > 2.0 && intersection.height > 2.0 {
                            hasOverlap = true
                            break outer
                        }
                    }
                }
            }
            guard !hasOverlap else { continue }

            // Even with Dock auto-hide enabled on a Desktop Space, AppKit reserves a ~4pt Dock
            // activation strip along the Dock edge; only a Full Screen Space has zero Dock inset.
            let noDockInset = abs(display.visibleFrame.minX - display.fullFrame.minX) <= 1.5
                && abs(display.visibleFrame.maxX - display.fullFrame.maxX) <= 1.5
                && abs(display.visibleFrame.maxY - display.fullFrame.maxY) <= 1.5

            func matchesFullScreenVerticalSpan(_ rect: CGRect, id: Int) -> Bool {
                guard abs(rect.maxY - display.fullFrame.maxY) <= 2.0 else { return false }
                let coversTopMenuBar = abs(rect.minY - display.fullFrame.minY) <= 2.0
                if coversTopMenuBar { return true }
                if display.safeTopInset > 0,
                   noDockInset,
                   rect.minY >= display.fullFrame.minY - 2.0,
                   rect.minY <= display.fullFrame.minY + display.safeTopInset + 6.0 {
                    return true
                }
                // Hovering the top edge inside a Full Screen Space slides the temporary menu bar
                // and titlebar down (~24..80pt) while keeping zero Dock inset and bottom alignment.
                if previouslyFullScreenIDs.contains(id),
                   noDockInset,
                   rect.minY >= display.fullFrame.minY - 2.0,
                   rect.minY <= display.fullFrame.minY + display.safeTopInset + 90.0 {
                    return true
                }
                return false
            }

            if group.count == 1 {
                let item = group[0]
                guard matchesFullScreenVerticalSpan(item.rect, id: item.id) else { continue }
                let spansFullWidth = abs(item.rect.minX - display.fullFrame.minX) <= 2.0
                    && abs(item.rect.maxX - display.fullFrame.maxX) <= 2.0
                let touchesSideInSplitView = noDockInset
                    && item.rect.width >= display.fullFrame.width * 0.25
                    && (abs(item.rect.minX - display.fullFrame.minX) <= 2.0
                        || abs(item.rect.maxX - display.fullFrame.maxX) <= 2.0)
                if spansFullWidth || touchesSideInSplitView {
                    fullScreenIDs.insert(item.id)
                }
            } else if group.count == 2, noDockInset {
                let sorted = group.sorted { $0.rect.minX < $1.rect.minX }
                let left = sorted[0]
                let right = sorted[1]
                // macOS Split View Full Screen inserts a divider bar (>= 4pt) between the two panes,
                // whereas TermYes packs two desktop columns edge-to-edge with 0pt seam.
                let hasSplitViewDivider = (right.rect.minX - left.rect.maxX) >= 4.0
                if hasSplitViewDivider,
                   abs(left.rect.minX - display.fullFrame.minX) <= 2.0,
                   abs(right.rect.maxX - display.fullFrame.maxX) <= 2.0,
                   matchesFullScreenVerticalSpan(left.rect, id: left.id),
                   matchesFullScreenVerticalSpan(right.rect, id: right.id) {
                    fullScreenIDs.insert(left.id)
                    fullScreenIDs.insert(right.id)
                }
            }
        }
        return fullScreenIDs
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
        fullScreenIDs: Set<Int> = [],
        restoreMinimized: Bool
    ) -> [Int] {
        liveWindows.compactMap { window in
            guard !fullScreenIDs.contains(window.id) else {
                return nil
            }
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

    private func screenUnderPointer(in screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        let pointer = NSEvent.mouseLocation
        return screens.first(where: { $0.frame.contains(pointer) })
    }

    // MARK: - Per-Terminal Watchdog Automation

    private static let watchdogWindowSummariesScriptSource = """
    set summaries to {}
    tell application id "com.apple.Terminal"
        repeat with currentWindow in windows
            try
                set currentID to id of currentWindow
                if class of currentID is integer then
                    if currentID > 0 then
                        if (count of tabs of currentWindow) > 0 then
                            set winName to ""
                            try
                                set winName to name of currentWindow
                            end try
                            set tabBusy to false
                            try
                                set tabBusy to busy of selected tab of currentWindow
                            end try
                            set tabProcs to {}
                            try
                                set tabProcs to processes of selected tab of currentWindow
                            end try
                            set end of summaries to {currentID, winName, tabBusy, tabProcs}
                        end if
                    end if
                end if
            on error messageText number errorNumber
                if errorNumber is -1743 then error messageText number errorNumber
            end try
        end repeat
    end tell
    return summaries
    """

    func readUserTerminalWindowSummaries() -> [TerminalWindowSummary]? {
        guard scriptExecutor != nil || terminalApplication() != nil else {
            return []
        }
        guard let result = executeAppleScript(Self.watchdogWindowSummariesScriptSource) else {
            return nil
        }
        guard result.numberOfItems > 0 else {
            badgeController.synchronizeIdentity(liveWindowIDs: [], excludedWindowIDs: [])
            return []
        }

        struct RawItem {
            let id: Int
            let name: String
            let isBusy: Bool
            let processes: [String]
        }

        var rawItems: [RawItem] = []
        rawItems.reserveCapacity(result.numberOfItems)
        for index in 1...result.numberOfItems {
            guard let item = result.atIndex(index),
                  item.descriptorType == typeAEList,
                  item.numberOfItems >= 4,
                  let idDesc = item.atIndex(1),
                  idDesc.descriptorType == typeSInt32 else { continue }
            let id = Int(idDesc.int32Value)
            guard id > 0 else { continue }
            let name = item.atIndex(2)?.stringValue ?? ""
            let isBusy = item.atIndex(3)?.booleanValue ?? false
            let procs = Self.parseStringList(item.atIndex(4))
            rawItems.append(RawItem(id: id, name: name, isBusy: isBusy, processes: procs))
        }

        let allLiveIDs = rawItems.map(\.id)
        _ = stableWindowOrder(targetIDs: allLiveIDs, allLiveIDs: allLiveIDs)
        let excluded = Set(continueWindowIDs.values)
        badgeController.synchronizeIdentity(
            liveWindowIDs: orderedWindowIDs,
            excludedWindowIDs: excluded
        )

        var summaries: [TerminalWindowSummary] = []
        for raw in rawItems where !excluded.contains(raw.id) {
            guard let number = badgeController.badgeNumber(for: raw.id) else { continue }
            summaries.append(
                TerminalWindowSummary(
                    windowID: raw.id,
                    badgeNumber: number,
                    badgeLabel: WindowBadgeTracker.circledLabel(for: number),
                    windowName: raw.name,
                    isBusy: raw.isBusy,
                    processes: raw.processes
                )
            )
        }
        return summaries.sorted { $0.badgeNumber < $1.badgeNumber }
    }

    private static func escapeAppleScriptString(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    nonisolated static func ttySessionIdentifier(for ttyPath: String) -> String? {
        guard ttyPath.hasPrefix("/dev/") else { return nil }
        var st = stat()
        guard stat(ttyPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFCHR else {
            return nil
        }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_TTY, Int32(bitPattern: UInt32(st.st_rdev))]
        var byteCount: Int = 0
        guard sysctl(&mib, 4, nil, &byteCount, nil, 0) == 0, byteCount > 0 else {
            return nil
        }
        let stride = MemoryLayout<kinfo_proc>.stride
        let capacity = (byteCount / stride) + 8
        var procs = Array(repeating: kinfo_proc(), count: capacity)
        var actualBytes = capacity * stride
        guard sysctl(&mib, 4, &procs, &actualBytes, nil, 0) == 0 else {
            return nil
        }
        let count = actualBytes / stride
        guard count > 0 else { return nil }
        let slice = procs.prefix(count).filter { $0.kp_proc.p_pid > 0 }
        guard !slice.isEmpty else { return nil }
        // Prefer the oldest root process attached to this PTY (typically login or initial shell).
        let leader = slice.min { lhs, rhs in
            let lt = (lhs.kp_proc.p_starttime.tv_sec, lhs.kp_proc.p_starttime.tv_usec, lhs.kp_proc.p_pid)
            let rt = (rhs.kp_proc.p_starttime.tv_sec, rhs.kp_proc.p_starttime.tv_usec, rhs.kp_proc.p_pid)
            return lt < rt
        }!
        return "\(leader.kp_proc.p_pid):\(leader.kp_proc.p_starttime.tv_sec).\(leader.kp_proc.p_starttime.tv_usec)"
    }

    func readWatchdogObservation(windowID: Int, expectedTTY: String? = nil) -> TerminalTabObservation? {
        guard windowID > 0 else { return nil }
        if let expectedTTY, expectedTTY.isEmpty {
            return nil
        }
        guard scriptExecutor != nil || terminalApplication() != nil else {
            return nil
        }
        let source: String
        if let expectedTTY {
            let escapedTTY = Self.escapeAppleScriptString(expectedTTY)
            source = """
            tell application id "com.apple.Terminal"
                if not (exists (first window whose id is \(windowID))) then
                    return {}
                end if
                set targetWindow to first window whose id is \(windowID)
                if (count of tabs of targetWindow) is 0 then
                    return {}
                end if
                set matchedTabs to (every tab of targetWindow whose tty is "\(escapedTTY)")
                if (count of matchedTabs) is not 1 then
                    return {}
                end if
                set targetTab to item 1 of matchedTabs
                if not (selected of targetTab) then
                    return {}
                end if
                set winName to ""
                try
                    set winName to name of targetWindow
                end try
                set tabTTY to tty of targetTab
                set tabBusy to false
                try
                    set tabBusy to busy of targetTab
                end try
                set tabProcs to {}
                try
                    set tabProcs to processes of targetTab
                end try
                set tabContents to ""
                try
                    set tabContents to contents of targetTab
                end try
                return {winName, tabTTY, tabBusy, tabProcs, tabContents}
            end tell
            """
        } else {
            source = """
            tell application id "com.apple.Terminal"
                if not (exists (first window whose id is \(windowID))) then
                    return {}
                end if
                set targetWindow to first window whose id is \(windowID)
                if (count of tabs of targetWindow) is 0 then
                    return {}
                end if
                set targetTab to selected tab of targetWindow
                set winName to ""
                try
                    set winName to name of targetWindow
                end try
                set tabTTY to ""
                try
                    set tabTTY to tty of targetTab
                end try
                set tabBusy to false
                try
                    set tabBusy to busy of targetTab
                end try
                set tabProcs to {}
                try
                    set tabProcs to processes of targetTab
                end try
                set tabContents to ""
                try
                    set tabContents to contents of targetTab
                end try
                return {winName, tabTTY, tabBusy, tabProcs, tabContents}
            end tell
            """
        }
        guard let result = executeAppleScript(source),
              result.descriptorType == typeAEList,
              result.numberOfItems >= 5 else {
            return nil
        }
        let winName = result.atIndex(1)?.stringValue ?? ""
        let tabTTY = (result.atIndex(2)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tabTTY.isEmpty else { return nil }
        if let expectedTTY, tabTTY != expectedTTY {
            return nil
        }
        let isBusy = result.atIndex(3)?.booleanValue ?? false
        let processes = Self.parseStringList(result.atIndex(4))
        let contents = result.atIndex(5)?.stringValue ?? ""
        let sessionID = scriptExecutor == nil ? Self.ttySessionIdentifier(for: tabTTY) : nil
        return TerminalTabObservation(
            windowID: windowID,
            tty: tabTTY,
            sessionID: sessionID,
            windowName: winName,
            isBusy: isBusy,
            processes: processes,
            contents: contents
        )
    }

    func sendWatchdogInput(target: TerminalTabTarget, text: String) -> String? {
        guard target.windowID > 0 else { return "无效的终端窗口 ID" }
        let trimmedTTY = target.tty.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTTY.isEmpty else { return "缺少目标终端标签页 TTY 身份" }
        guard let expectedAgent = target.agentProcess, !expectedAgent.isEmpty else {
            return "未确认目标终端正在运行受支持的 Agent"
        }
        guard scriptExecutor != nil || terminalApplication() != nil else {
            return "Terminal 未运行"
        }
        if scriptExecutor == nil, let expectedSession = target.sessionID {
            guard Self.ttySessionIdentifier(for: trimmedTTY) == expectedSession else {
                return "目标标签页底层会话已重建或变更，已取消自动输入"
            }
        }
        let escapedText = Self.escapeAppleScriptString(text)
        let escapedTTY = Self.escapeAppleScriptString(trimmedTTY)
        let source = """
        tell application id "com.apple.Terminal"
            if not (exists (first window whose id is \(target.windowID))) then
                return {"未找到目标终端窗口", {}}
            end if
            set targetWindow to first window whose id is \(target.windowID)
            if (count of tabs of targetWindow) is 0 then
                return {"目标终端窗口没有可用标签页", {}}
            end if
            set matchedTabs to (every tab of targetWindow whose tty is "\(escapedTTY)")
            if (count of matchedTabs) is not 1 then
                return {"未找到绑定的目标终端标签页", {}}
            end if
            set targetTab to item 1 of matchedTabs
            if not (selected of targetTab) then
                return {"当前窗口已切换到其他标签页，已取消向旧会话发送输入", {}}
            end if
            if (tty of selected tab of targetWindow) is not "\(escapedTTY)" then
                return {"当前活动标签页身份不匹配，已取消发送", {}}
            end if
            set tabProcs to processes of targetTab
            if (count of tabProcs) is 0 then
                return {"无法确认目标标签页进程列表", {}}
            end if
            return {"READY", tabProcs}
        end tell
        """
        guard let preflight = executeAppleScript(source),
              preflight.descriptorType == typeAEList,
              preflight.numberOfItems >= 2 else {
            return "Terminal 自动化校验调用失败"
        }
        let status = preflight.atIndex(1)?.stringValue ?? "校验失败"
        guard status == "READY" else {
            return status
        }
        let liveProcs = Self.parseStringList(preflight.atIndex(2))
        let checkObs = TerminalTabObservation(
            windowID: target.windowID,
            tty: trimmedTTY,
            sessionID: target.sessionID,
            windowName: expectedAgent,
            isBusy: true,
            processes: liveProcs,
            contents: ""
        )
        guard TerminalHealthAnalyzer.supportedRecoveryAgent(from: checkObs) == expectedAgent else {
            return "目标标签页运行进程已不再是 \(expectedAgent)，已取消发送"
        }
        let writeSource = """
        tell application id "com.apple.Terminal"
            if not (exists (first window whose id is \(target.windowID))) then
                return "未找到目标终端窗口"
            end if
            set targetWindow to first window whose id is \(target.windowID)
            set matchedTabs to (every tab of targetWindow whose tty is "\(escapedTTY)")
            if (count of matchedTabs) is not 1 then
                return "未找到绑定的目标终端标签页"
            end if
            set targetTab to item 1 of matchedTabs
            if not (selected of targetTab) then
                return "当前窗口已切换到其他标签页，已取消发送"
            end if
            do script "\(escapedText)" in targetTab
            return ""
        end tell
        """
        guard let result = executeAppleScript(writeSource) else {
            return "Terminal 自动化调用失败"
        }
        let message = result.stringValue ?? ""
        return message.isEmpty ? nil : message
    }

    private static func parseStringList(_ descriptor: NSAppleEventDescriptor?) -> [String] {
        guard let descriptor else { return [] }
        if descriptor.descriptorType == typeAEList {
            guard descriptor.numberOfItems > 0 else { return [] }
            return (1...descriptor.numberOfItems).compactMap { descriptor.atIndex($0)?.stringValue }
        }
        if let single = descriptor.stringValue, !single.isEmpty {
            return [single]
        }
        return []
    }
}

extension TerminalWatchdogController {
    static let shared: TerminalWatchdogController = {
        let controller = TerminalWatchdogController()
        controller.configure(
            dependencies: Dependencies(
                listWindows: { TerminalManager.shared.readUserTerminalWindowSummaries() },
                readTab: { windowID, expectedTTY in
                    TerminalManager.shared.readWatchdogObservation(windowID: windowID, expectedTTY: expectedTTY)
                },
                sendTabInput: { target, text in
                    TerminalManager.shared.sendWatchdogInput(target: target, text: text)
                },
                syncMonitoredBadges: { TerminalManager.shared.setMonitoredWindowIDs($0) },
                now: { Date() },
                sleep: { seconds in
                    guard seconds > 0 else { return }
                    let nanos = UInt64((seconds * 1_000_000_000).rounded())
                    try? await Task.sleep(nanoseconds: nanos)
                }
            )
        )
        TerminalManager.shared.onWindowMembershipChanged = { [weak controller] in
            controller?.refreshWindowList()
        }
        return controller
    }()
}
