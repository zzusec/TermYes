import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceDidActivateApplication(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        GlobalHotKeyController.shared.activateSavedShortcut()
        LaunchAtLoginController.shared.refresh()
        TerminalManager.shared.start()
        TerminalWatchdogController.shared.start()
        ScheduledContinueController.shared.start()
        AgentGuardController.shared.start()
        AgentAutoUpdateController.shared.start()
        UpdateController.shared.start()
    }

    @objc private func workspaceDidActivateApplication(_ notification: Notification) {
        LaunchAtLoginController.shared.refresh()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        TerminalManager.shared.showDashboard()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        TerminalWatchdogController.shared.stop()
        AgentGuardController.shared.stop()
        AgentAutoUpdateController.shared.stop()
        if !UpdateController.shared.isInstallingUpdate {
            TerminalManager.shared.prepareForTermination()
        }
    }
}

@main
struct TermYesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var manager = TerminalManager.shared
    @StateObject private var watchdog = TerminalWatchdogController.shared
    @StateObject private var hotKeys = GlobalHotKeyController.shared
    @StateObject private var scheduledContinue = ScheduledContinueController.shared
    @StateObject private var updater = UpdateController.shared
    @StateObject private var agentGuard = AgentGuardController.shared
    @StateObject private var agentAutoUpdate = AgentAutoUpdateController.shared
    @StateObject private var loginItem = LaunchAtLoginController.shared

    private var updateVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        return "版本 v\(version)"
    }

    private func showIssue(_ title: String, detail: String, style: NSAlert.Style = .warning) {
        let alert = MenuPresentation.detailsAlert(title: title, detail: detail)
        alert.alertStyle = style
        NSApplication.shared.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(detail, forType: .string)
        }
    }

    private func promptCustomWatchdogInterval(for summary: TerminalWindowSummary) {
        let windowID = summary.windowID
        let alert = NSAlert()
        alert.messageText = MenuPresentation.title("\(summary.badgeLabel) 自定义检测间隔")
        alert.informativeText = "可输入「4分30秒」「4:30」「4m30s」「4.5」（分钟）或「270s」（10 秒 ～ 24 小时），确认后立即对该终端开启监控。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "确定并开启")
        alert.addButton(withTitle: "取消")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = watchdog.intervalTitle(for: windowID)
        field.placeholderString = "例如：4分30秒 或 4:30"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        NSApplication.shared.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let raw = field.stringValue
        guard let seconds = TerminalHealthAnalyzer.parseInterval(raw) else {
            showIssue(
                "检测间隔格式无效",
                detail: "无法解析「\(raw)」。\n请输入 10 秒 ～ 24 小时之间的时长，例如：4分30秒、4:30、4m30s、4.5 或 270s。"
            )
            return
        }
        watchdog.setCheckInterval(seconds, for: windowID, enableMonitoring: true)
    }

    private var detectedAgents: [AgentGuardClient] {
        agentGuard.clients.filter(\.detected)
    }

    private var managedDetectedAgents: [AgentGuardClient] {
        detectedAgents.filter(\.isManaged)
    }

    private var configuredAgentCount: Int {
        managedDetectedAgents.filter(isAgentConfigured).count
    }

    private func isAgentConfigured(_ client: AgentGuardClient) -> Bool {
        client.configurationReady
    }

    private var orderedDetectedAgents: [AgentGuardClient] {
        detectedAgents.sorted { left, right in
            func rank(_ client: AgentGuardClient) -> Int {
                if !client.isManaged { return 4 }
                if !isAgentConfigured(client) { return 0 }
                if client.liveStatus == "failed" { return 1 }
                if client.liveStatus != "passed" { return 2 }
                return 3
            }
            let leftRank = rank(left)
            let rightRank = rank(right)
            return leftRank == rightRank ? left.name < right.name : leftRank < rightRank
        }
    }

    private func agentStatusText(_ client: AgentGuardClient) -> String {
        if !client.isManaged { return "已退出管理（原生权限）" }
        if agentGuard.lastCheckFailed { return "本次检查失败，状态未确认" }
        if client.isGuardPaused { return client.pauseDescription }
        if !isAgentConfigured(client) { return "配置待修复" }
        if client.isVerified { return "实测通过" }
        if client.requestStatus == "failed" { return "请求/免确认失败" }
        if client.guardLiveStatus == "failed" { return "守卫未加载" }
        if client.liveStatus == "stale" { return "配置已变化，待重测" }
        if client.liveStatus == "unsupported" { return "暂不支持实测" }
        return "待实测"
    }

    private func agentStatusIcon(_ client: AgentGuardClient) -> String {
        if !client.isManaged { return "minus.square" }
        if agentGuard.lastCheckFailed { return "exclamationmark.triangle.fill" }
        if client.isGuardPaused { return "pause.circle" }
        if !isAgentConfigured(client) { return "xmark.square" }
        if client.isVerified { return "checkmark.square.fill" }
        if client.liveStatus == "failed" { return "exclamationmark.triangle.fill" }
        return "questionmark.square"
    }

    private func updateItem(for client: AgentGuardClient) -> AgentAutoUpdateReport.Item? {
        agentAutoUpdate.cliItems.first { $0.client == client.id }
    }

    private func agentVersionText(_ client: AgentGuardClient) -> String {
        guard let item = updateItem(for: client), let version = item.currentVersion, !version.isEmpty else {
            return client.name
        }
        return "\(client.name) · v\(version)"
    }

    private func agentVersionDetail(_ client: AgentGuardClient) -> String {
        guard let item = updateItem(for: client) else { return "版本信息待检测" }
        return item.versionDescription + " · " + item.stateDescription
    }

    @ViewBuilder
    private var shortcutMenuContent: some View {
        Text("显示并排列快捷键")
        ForEach(GlobalShortcut.allCases) { shortcut in
            Toggle(
                shortcut.menuTitle,
                isOn: Binding(
                    get: { hotKeys.selectedShortcut == shortcut },
                    set: { selected in
                        if selected { hotKeys.setShortcut(shortcut) }
                    }
                )
            )
        }

        if hotKeys.selectedShortcut == .commandP {
            Text("⌘P 占用“打印”快捷键")
        } else if hotKeys.selectedShortcut == .commandO {
            Text("⌘O 占用“打开”快捷键")
        }
        if let error = hotKeys.registrationError {
            Button("快捷键未启用 · 查看原因…") {
                showIssue("快捷键未启用", detail: error)
            }
        }
    }

    private func agentMenu(_ client: AgentGuardClient) -> some View {
        Menu {
            Text(MenuPresentation.title(agentVersionDetail(client)))
            Text(MenuPresentation.title(agentStatusText(client)))
            Divider()
            if !client.isManaged {
                Button("纳入管理并启用守卫") { agentGuard.repair(client) }
            } else {
                if client.isGuardPaused {
                    Button("恢复守卫") { agentGuard.resume(client) }
                } else {
                    Button("暂停 15 分钟") { agentGuard.pause(client, minutes: 15) }
                    Button("暂停 1 小时") { agentGuard.pause(client, minutes: 60) }
                }
                Divider()
                Button("实测（模型请求）") {
                    if client.liveStatus == "unsupported" {
                        showIssue("\(client.name) 尚未实测", detail: client.liveReason ?? "该客户端暂不支持端到端验证，不能标为就绪。")
                    } else {
                        agentGuard.verify(client)
                    }
                }
                .disabled(client.isGuardPaused)
                if !isAgentConfigured(client) {
                    Button("修复配置") { agentGuard.repair(client) }
                }
                Divider()
                Button("退出管理并恢复权限") { agentGuard.unmanage(client) }
            }
        } label: {
            Label(MenuPresentation.title(agentVersionText(client)), systemImage: agentStatusIcon(client))
        }
        .disabled(agentGuard.isWorking)
    }

    // Type erasure permits another native submenu without growing the opaque
    // SwiftUI return type recursively. Every level keeps at most six Agents.
    private func agentMenuEntries<Client: Identifiable, Content: View>(
        _ clients: [Client], content: @escaping (Client) -> Content
    ) -> AnyView {
        let page = MenuPresentation.page(clients)
        return AnyView(Group {
            ForEach(page.visible, content: content)
            if !page.remaining.isEmpty {
                Menu("更多 Agent") {
                    agentMenuEntries(page.remaining, content: content)
                }
            }
        })
    }

    private var versionMenu: some View {
        let items = agentAutoUpdate.cliItems.sorted {
            $0.status != "upToDate" && $1.status == "upToDate"
        }
        return Menu("Agent 版本（\(items.count)）") {
            Button(agentAutoUpdate.isRunning ? "检测中…" : "重新扫描版本") {
                agentAutoUpdate.scanVersions()
            }
            .disabled(agentAutoUpdate.isRunning)
            if items.isEmpty {
                Text(MenuPresentation.title(agentAutoUpdate.message))
            } else {
                Text("上次检测 \(agentAutoUpdate.lastRunDescription)")
                Divider()
                agentMenuEntries(items) { item in
                    Button(MenuPresentation.title(item.versionTitle)) {
                        showIssue(item.client + " · 版本对比", detail: item.diagnosticDetails, style: .informational)
                    }
                }
            }
        }
    }

    private func watchdogIntervalMenu(for summary: TerminalWindowSummary) -> some View {
        let windowID = summary.windowID
        let current = watchdog.effectiveCheckInterval(for: windowID)
        let presets = TerminalHealthAnalyzer.presetIntervals
        let hasCustomValue = !presets.contains { abs($0 - current) < 0.5 }
        return Menu(MenuPresentation.title("检测间隔：\(watchdog.intervalTitle(for: windowID))")) {
            if hasCustomValue {
                Toggle(
                    MenuPresentation.title("\(TerminalHealthAnalyzer.formatInterval(current))（自定义）"),
                    isOn: Binding(get: { true }, set: { _ in watchdog.setCheckInterval(current, for: windowID, enableMonitoring: true) })
                )
                Divider()
            }
            ForEach(presets, id: \.self) { preset in
                Toggle(
                    MenuPresentation.title(TerminalHealthAnalyzer.formatInterval(preset)),
                    isOn: Binding(
                        get: { abs(current - preset) < 0.5 },
                        set: { selected in
                            if selected {
                                watchdog.setCheckInterval(preset, for: windowID, enableMonitoring: true)
                            }
                        }
                    )
                )
            }
            Divider()
            Button("自定义间隔…") {
                promptCustomWatchdogInterval(for: summary)
            }
        }
    }

    private func watchdogWindowMenu(_ summary: TerminalWindowSummary) -> some View {
        let windowID = summary.windowID
        let state = watchdog.monitorStates[windowID]
        return Menu {
            Toggle(
                MenuPresentation.title("启用监控（每 \(watchdog.intervalTitle(for: windowID))）"),
                isOn: Binding(
                    get: { watchdog.isMonitoring(windowID) },
                    set: { watchdog.setMonitoring($0, for: windowID) }
                )
            )
            Toggle(
                "仅提醒（不自动输入）",
                isOn: Binding(
                    get: { watchdog.isNotifyOnly(windowID) },
                    set: { watchdog.setNotifyOnly($0, for: windowID) }
                )
            )
            watchdogIntervalMenu(for: summary)
            Text(MenuPresentation.title(watchdog.windowStatusDescription(for: windowID)))
            if let schedule = watchdog.windowScheduleDescription(for: windowID) {
                Text(MenuPresentation.title(schedule))
            }
            Divider()
            Button(watchdog.inFlightWindowIDs.contains(windowID) ? "检查中…" : "立即检查") {
                watchdog.checkNow(windowID: windowID)
            }
            .disabled(watchdog.inFlightWindowIDs.contains(windowID))
            Button("发送「重试」") {
                watchdog.triggerManualCommand(.retry, for: windowID)
            }
            Button("发送「继续」") {
                watchdog.triggerManualCommand(.continueWork, for: windowID)
            }
            if let detail = state?.lastActionDetail, !detail.isEmpty {
                Divider()
                Button("最近触发记录…") {
                    showIssue("\(summary.badgeLabel) 监控记录", detail: detail)
                }
            }
        } label: {
            Label(
                MenuPresentation.title(watchdog.windowMenuLabel(for: summary)),
                systemImage: watchdog.menuStatusIcon(for: windowID)
            )
        }
    }

    private func watchdogMenuEntries(_ windows: [TerminalWindowSummary]) -> AnyView {
        let page = MenuPresentation.page(windows)
        return AnyView(Group {
            ForEach(page.visible) { summary in
                watchdogWindowMenu(summary)
            }
            if !page.remaining.isEmpty {
                Menu("更多终端") {
                    watchdogMenuEntries(page.remaining)
                }
            }
        })
    }

    var body: some Scene {
        MenuBarExtra {
            if case .error(let error) = manager.phase {
                Button("终端连接异常 · 查看原因…") {
                    showIssue("终端连接异常", detail: error)
                }
            }
            Menu("自动排列") {
                Toggle(
                    "显示终端",
                    isOn: Binding(
                        get: { manager.phase == .visible },
                        set: { $0 ? manager.showDashboard() : manager.hideDashboard() }
                    )
                )
                if manager.phase == .visible, manager.terminalWindowCount >= 2 {
                    Text(MenuPresentation.title(manager.isLayoutAligned ? "实时检测：已对齐（\(manager.terminalWindowCount) 窗口）" : "实时检测：正在对齐…"))
                } else if manager.phase == .visible, manager.terminalWindowCount == 1 {
                    Text("实时检测：单窗口默认尺寸")
                }
                if !manager.automationAuthorized {
                    Divider()
                    Button("打开自动化设置…") {
                        manager.openAutomationSettings()
                    }
                }
                Divider()
                shortcutMenuContent
            }
            Menu(MenuPresentation.title(watchdog.rootMenuTitle)) {
                if watchdog.terminalWindows.isEmpty {
                    Text("当前无打开的终端窗口")
                    Button("刷新终端列表") {
                        watchdog.refreshWindowList()
                    }
                } else {
                    if watchdog.monitoredCount > 0 {
                        Button("全部立即检查") {
                            watchdog.checkAllMonitoredNow()
                        }
                        Button("关闭全部监控") {
                            watchdog.disableAllMonitoring()
                        }
                    } else {
                        Text(MenuPresentation.title("报错发重试 · 卡 20 分钟发继续"))
                    }
                    Button("刷新终端列表") {
                        watchdog.refreshWindowList()
                    }
                    Divider()
                    watchdogMenuEntries(watchdog.terminalWindows)
                }
            }
            versionMenu
            Menu("命令守卫") {
                if agentGuard.lastCheckFailed {
                    Button("守卫检测失败 · 查看原因…") {
                        showIssue("守卫检测失败", detail: agentGuard.diagnosticDetails)
                    }
                    Text(MenuPresentation.title(agentGuard.message))
                    Divider()
                }
                Button(agentGuard.isWorking ? "实测中…" : "全部实测（模型请求）") {
                    agentGuard.verifyAll()
                }
                .disabled(agentGuard.isWorking || managedDetectedAgents.isEmpty)
                if configuredAgentCount < managedDetectedAgents.count {
                    Button(agentGuard.isWorking ? "修复中…" : "修复配置（\(managedDetectedAgents.count - configuredAgentCount)）") {
                        agentGuard.repairUnready()
                    }
                    .disabled(agentGuard.isWorking)
                }
                Button("刷新状态") { agentGuard.refresh() }
                    .disabled(agentGuard.isWorking)
                Divider()
                agentMenuEntries(orderedDetectedAgents, content: agentMenu)
                Divider()
                Menu("设置与继续") {
                    Toggle("启用后台守卫管理", isOn: Binding(
                        get: { agentGuard.guardManagementEnabled },
                        set: { agentGuard.setGuardManagementEnabled($0) }
                    ))
                    Toggle("自动实测（会调用模型）", isOn: Binding(
                        get: { agentGuard.autoVerifyEnabled },
                        set: { agentGuard.setAutoVerifyEnabled($0) }
                    ))
                    Divider()
                    Button(scheduledContinue.continuing ? "正在继续…" : "立即执行一次继续") {
                        scheduledContinue.continueNow()
                    }
                    .disabled(scheduledContinue.continuing)
                    if let status = scheduledContinue.lastContinueStatus {
                        Text(MenuPresentation.title(status))
                    }
                    Button("查看最近继续结果…") {
                        scheduledContinue.refreshSavedContinueResults()
                        let report = scheduledContinue.lastContinueReport ?? "当前暂无已保存的继续任务结果（结果在本地 0600 私有文件中最多保留 7 天）。"
                        showIssue("最近继续结果", detail: report, style: .informational)
                    }
                    if scheduledContinue.lastContinueReport != nil {
                        Button("清除已保存继续结果") {
                            scheduledContinue.clearSavedContinueResults()
                        }
                    }
                }
                Menu("更新") {
                    Text(MenuPresentation.title("危险清单 v\(agentGuard.clients.first?.policyVersion ?? 0)\(agentGuard.clients.first?.policyError == true ? " · 异常" : "")"))
                    Button("更新清单") { agentGuard.checkPolicy() }
                        .disabled(agentGuard.isWorking)
                    Divider()
                    ForEach(AgentAutoUpdateController.AutoUpdateMode.allCases) { updateMode in
                        Toggle(updateMode.menuTitle, isOn: Binding(
                            get: { agentAutoUpdate.mode == updateMode },
                            set: { selected in
                                if selected { agentAutoUpdate.setMode(updateMode) }
                            }
                        ))
                    }
                    Divider()
                    Button(agentAutoUpdate.isRunning ? "更新中…" : "更新 Agent 与扩展") {
                        agentAutoUpdate.runNow()
                    }
                    .disabled(agentAutoUpdate.isRunning)
                    if !agentAutoUpdate.details.isEmpty {
                        Button("更新详情…") {
                            showIssue("更新详情", detail: agentAutoUpdate.details)
                        }
                    }
                }
            }
            Divider()
            Toggle("登录时自动启动", isOn: Binding(
                get: { loginItem.isRequested },
                set: { loginItem.setEnabled($0) }
            ))
            .onAppear { loginItem.refresh() }
            if loginItem.status == .requiresApproval {
                Button(MenuPresentation.title(loginItem.statusDescription + "…")) { loginItem.openSettings() }
            }
            if let issue = loginItem.issue {
                Button("自启动设置失败 · 查看原因…") {
                    showIssue("登录时自启动", detail: issue + "\n\n" + loginItem.statusDescription)
                }
            }
            Text(MenuPresentation.title(updateVersionText))
            Button(updater.isChecking ? "检查中…" : updater.isDownloading || updater.isInstallingUpdate ? "更新中…" : "检查更新") {
                updater.checkForUpdates()
            }
            .disabled(updater.isChecking || updater.isDownloading || updater.isInstallingUpdate)
            if let version = updater.availableVersion, !updater.isDownloading, !updater.isInstallingUpdate {
                Button(MenuPresentation.title("重试安装 v\(version)")) { updater.installAvailableUpdate() }
                    .disabled(updater.isChecking)
            }
            if let issue = updater.updateIssue {
                Button("更新失败 · 查看原因…") {
                    showIssue("更新失败", detail: issue)
                }
            }
            Divider()
            Button("退出 TermYes") {
                NSApplication.shared.terminate(nil)
            }
        } label: {
            Image(systemName: "rectangle.grid.2x2")
        }
        .menuBarExtraStyle(.menu)
    }

    private var currentAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
    }
}
