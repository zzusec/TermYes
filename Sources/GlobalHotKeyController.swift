@preconcurrency import Carbon.HIToolbox
import AppKit
import Combine
import Foundation

private let termosaicHotKeyEventHandler: EventHandlerUPP = { _, _, _ in
    Task { @MainActor in
        TerminalManager.shared.advanceDashboard()
    }
    return noErr
}

enum GlobalShortcut: String, CaseIterable, Identifiable {
    case commandO
    case commandP
    case commandOptionO
    case commandShiftO
    case controlOptionCommandO
    case disabled

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .commandP: return "⌘P"
        case .commandO: return "⌘O"
        case .commandOptionO: return "⌥⌘O"
        case .commandShiftO: return "⇧⌘O"
        case .controlOptionCommandO: return "⌃⌥⌘O"
        case .disabled: return "关闭"
        }
    }

    var menuTitle: String {
        self == .disabled ? "关闭全局快捷键" : displayName
    }

    fileprivate var carbonModifiers: UInt32 {
        switch self {
        case .commandP, .commandO:
            return UInt32(cmdKey)
        case .commandOptionO:
            return UInt32(cmdKey | optionKey)
        case .commandShiftO:
            return UInt32(cmdKey | shiftKey)
        case .controlOptionCommandO:
            return UInt32(cmdKey | optionKey | controlKey)
        case .disabled:
            return 0
        }
    }

    fileprivate var carbonKeyCode: UInt32 {
        self == .commandP ? UInt32(kVK_ANSI_P) : UInt32(kVK_ANSI_O)
    }

    static var saved: GlobalShortcut {
        guard let raw = UserDefaults.standard.string(forKey: "globalShortcut"),
              let shortcut = GlobalShortcut(rawValue: raw) else {
            return .commandO
        }
        return shortcut
    }
}

@MainActor
final class GlobalHotKeyController: ObservableObject {
    static let shared = GlobalHotKeyController()

    @Published private(set) var selectedShortcut = GlobalShortcut.saved
    @Published private(set) var registrationError: String?

    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var transitionReapplyGeneration: UInt64 = 0
    private let hotKeyID = EventHotKeyID(signature: 0x544D4F53, id: 1) // TMOS

    private init() {}

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        for observer in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    func activateSavedShortcut() {
        observeSystemTransitions()
        setShortcut(GlobalShortcut.saved, persist: false)
    }

    /// macOS can silently drop Carbon hot-key registrations across sleep, hibernate,
    /// screen lock and fast user switching while the process keeps running; the menu
    /// then looks alive but the display-and-arrange key does nothing. Re-register on
    /// every transition so the key heals without relaunching the app.
    private func observeSystemTransitions() {
        guard workspaceObservers.isEmpty && distributedObservers.isEmpty else { return }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ]
        workspaceObservers = names.map { name in
            workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    GlobalHotKeyController.shared.reapplyCurrentShortcutAfterTransition()
                }
            }
        }
        distributedObservers.append(
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    GlobalHotKeyController.shared.reapplyCurrentShortcutAfterTransition()
                }
            }
        )
    }

    func reapplyCurrentShortcutAfterTransition() {
        guard selectedShortcut != .disabled else { return }
        let shortcut = selectedShortcut
        // Wake notifications can arrive before the WindowServer is ready to accept
        // hot keys again; retry once shortly after so a too-early attempt self-heals.
        // Bursts of wake/session notifications share a single delayed retry.
        setShortcut(shortcut, persist: false)
        transitionReapplyGeneration &+= 1
        let generation = transitionReapplyGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.transitionReapplyGeneration == generation,
                  self.selectedShortcut == shortcut,
                  self.selectedShortcut != .disabled else { return }
            self.setShortcut(shortcut, persist: false)
        }
    }

    func setShortcut(_ shortcut: GlobalShortcut, persist: Bool = true) {
        unregisterCurrentShortcut()
        selectedShortcut = shortcut
        registrationError = nil

        if persist {
            UserDefaults.standard.set(shortcut.rawValue, forKey: "globalShortcut")
        }
        guard shortcut != .disabled else { return }
        guard installEventHandlerIfNeeded() else { return }

        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.carbonKeyCode,
            shortcut.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &reference
        )

        guard status == noErr, let reference else {
            registrationError = Self.registrationFailure(shortcut, status: status)
            hotKey = nil
            return
        }
        hotKey = reference
    }

    static func registrationFailure(_ shortcut: GlobalShortcut, status: OSStatus) -> String {
        if status == eventHotKeyExistsErr {
            return "快捷键 \(shortcut.displayName) 已被其他应用占用（错误 \(status)）"
        }
        return "无法启用快捷键 \(shortcut.displayName)（错误 \(status)）"
    }

    private func installEventHandlerIfNeeded() -> Bool {
        guard eventHandler == nil else { return true }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            termosaicHotKeyEventHandler,
            1,
            &eventType,
            nil,
            &eventHandler
        )
        if status != noErr || eventHandler == nil {
            registrationError = "无法启用全局快捷键（错误 \(status)）"
            return false
        }
        return true
    }

    private func unregisterCurrentShortcut() {
        if let hotKey {
            UnregisterEventHotKey(hotKey)
            self.hotKey = nil
        }
    }
}
