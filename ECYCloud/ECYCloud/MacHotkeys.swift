#if os(macOS)
import Carbon.HIToolbox
import SwiftUI
import ECYCloudKit

@MainActor func showMacMainWindow(_ open: () -> Void) {
    NSApp.unhide(nil)
    if let window = MacMainWindow.existing("main", in: NSApp.windows) {
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
    } else {
        open()
    }
    NSApp.activate(ignoringOtherApps: true)
}

@MainActor @Observable final class MacHotkeyCenter {
    static let shared = MacHotkeyCenter()
    private(set) var failures: Set<HotkeyAction> = []
    @ObservationIgnored var openWindow: (() -> Void)?
    @ObservationIgnored private var session: ClientSession?
    @ObservationIgnored private var actions: [HotkeyAction] = []
    @ObservationIgnored private var references: [EventHotKeyRef] = []
    @ObservationIgnored private var handler: EventHandlerRef?
    // 关掉全局快捷键后由本程序窗口自己听键：只有客户端在前台时才收得到
    @ObservationIgnored private var localMonitor: Any?
    @ObservationIgnored private var working = false

    func start(_ session: ClientSession) {
        self.session = session
        resume()
    }
    // 录入新键位前先全部注销：已注册的组合键会被系统截走，窗口收不到按键
    func suspend() { _ = register([:]) }
    func resume() {
        if let session { failures = register(session.preferences.hotkeys) }
    }
    /// 键位被系统或其它程序占用时返回 false 且不保存
    func set(_ action: HotkeyAction, _ hotkey: Hotkey?) -> Bool {
        guard let session else { return false }
        var next = session.preferences.hotkeys
        next[action] = hotkey
        let failed = register(next)
        if failed.contains(action) { return false }
        failures = failed
        session.preferences.hotkeys = next
        return true
    }
    func reset() {
        session?.preferences.hotkeys = Hotkey.defaults
        resume()
    }

    private func register(_ hotkeys: [HotkeyAction: Hotkey]) -> Set<HotkeyAction> {
        references.forEach { UnregisterEventHotKey($0) }
        references = []
        actions = []
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        if session?.preferences.hotkeysGlobal == false {
            if !hotkeys.isEmpty {
                localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    let flags = event.modifierFlags
                    let pressed = Hotkey(modifiers: (flags.contains(.control) ? Hotkey.control : 0) | (flags.contains(.option) ? Hotkey.option : 0)
                                         | (flags.contains(.shift) ? Hotkey.shift : 0) | (flags.contains(.command) ? Hotkey.command : 0),
                                         keyCode: Int(event.keyCode))
                    guard !event.isARepeat, let action = hotkeys.first(where: { $0.value == pressed })?.key else { return event }
                    MacHotkeyCenter.shared.fire(action)
                    return nil
                }
            }
            return []
        }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                  MemoryLayout<EventHotKeyID>.size, nil, &id)
                MainActor.assumeIsolated {
                    let center = MacHotkeyCenter.shared
                    if center.actions.indices.contains(Int(id.id)) { center.fire(center.actions[Int(id.id)]) }
                }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        var symbolic: Unmanaged<CFArray>?
        let system = CopySymbolicHotKeys(&symbolic) == noErr ? symbolic?.takeRetainedValue() as? [[String: Any]] ?? [] : []
        var failed: Set<HotkeyAction> = []
        for (action, hotkey) in hotkeys {
            let flags = (hotkey.modifiers & Hotkey.control != 0 ? controlKey : 0) | (hotkey.modifiers & Hotkey.option != 0 ? optionKey : 0)
                | (hotkey.modifiers & Hotkey.shift != 0 ? shiftKey : 0) | (hotkey.modifiers & Hotkey.command != 0 ? cmdKey : 0)
            // 系统快捷键（聚焦搜索、截屏等）优先于程序注册的热键且注册不报错，只能先查表
            let taken = system.contains {
                $0[kHISymbolicHotKeyEnabled as String] as? Bool == true && $0[kHISymbolicHotKeyCode as String] as? Int == hotkey.keyCode
                    && $0[kHISymbolicHotKeyModifiers as String] as? Int == flags
            }
            var reference: EventHotKeyRef?
            if !taken, RegisterEventHotKey(UInt32(hotkey.keyCode), UInt32(flags), EventHotKeyID(signature: OSType(0x4543_5943), id: UInt32(actions.count)),
                                           GetApplicationEventTarget(), 0, &reference) == noErr, let reference {
                references.append(reference)
            } else {
                failed.insert(action)
            }
            actions.append(action)
        }
        return failed
    }

    private func fire(_ action: HotkeyAction) {
        guard let session else { return }
        if action == .window {
            if let window = MacMainWindow.existing("main", in: NSApp.windows), !window.isMiniaturized, NSApp.isActive {
                if session.preferences.closeToTray { window.performClose(nil) } else { window.miniaturize(nil) }
            } else {
                showMacMainWindow { openWindow?() }
            }
            return
        }
        guard session.phase == .signedIn, !working else { return }
        let connected = session.connection?.state == .connected
        working = true
        Task {
            defer { working = false }
            switch action {
            case .toggleConnection:
                if connected { await session.disconnectToStandby() } else { await session.connect() }
            case .systemProxy where connected:
                session.preferences.systemProxy.toggle()
                try? await session.applySystemProxySettings()
            case .tun where connected:
                session.preferences.tunEnabled.toggle()
                try? await session.applyTunSettings()
            case .modeRule: try? await session.setMode(.rule)
            case .modeGlobal: try? await session.setMode(.global)
            case .modeDirect: try? await session.setMode(.direct)
            default: break
            }
        }
    }
}

struct MacHotkeyWindowOpener: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View {
        content.onAppear { MacHotkeyCenter.shared.openWindow = { openWindow(id: "main") } }
    }
}

// 对应 Flutter hotkey_section.dart 的 HotkeysPage：设置页「全局快捷键」右侧设置按钮推入
struct MacHotkeysPage: View {
    let session: ClientSession
    @State private var recording: HotkeyAction?
    @Environment(\.colorScheme) private var scheme
    private let rowInsets = EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 24)
    var body: some View {
        let colors = ProductPalette(scheme: scheme)
        let center = MacHotkeyCenter.shared
        let hotkeys = session.preferences.hotkeys
        @Bindable var preferences = session.preferences
        FeatureSheet(title: L10n.t("快捷键"), appBar: true) {
            ScrollView {
                VStack(spacing: 0) {
                    Toggle(isOn: Binding(get: { preferences.hotkeysGlobal }, set: {
                        preferences.hotkeysGlobal = $0
                        center.resume()
                    })) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("全局快捷键"))
                            Text(L10n.t("开启后客户端在后台或窗口隐藏时也能使用快捷键，其它软件中相同的快捷键将失效；关闭后只在客户端窗口处于前台时生效"))
                                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.toggleStyle(ProductToggleStyle()).padding(rowInsets)
                    Divider()
                    ForEach(HotkeyAction.allCases) { action in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: action.title)
                                if center.failures.contains(action) {
                                    Text(L10n.t("注册失败，该组合键已被系统或其它程序占用")).font(.system(size: 12)).foregroundStyle(colors.danger)
                                        .fixedSize(horizontal: false, vertical: true)
                                } else if let conflict = hotkeys[action]?.conflict {
                                    Text(verbatim: conflict).font(.system(size: 12)).foregroundStyle(colors.warning).fixedSize(horizontal: false, vertical: true)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Button(hotkeys[action]?.label ?? L10n.t("未设置")) {
                                center.suspend()
                                recording = action
                            }.buttonStyle(ProductButtonStyle())
                        }.padding(rowInsets)
                        Divider()
                    }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("恢复默认"))
                            Text(L10n.t("恢复为预设键位；系统代理与 TUN 模式两项仅在已连接时生效"))
                                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Button(L10n.t("恢复默认")) { center.reset() }.buttonStyle(ProductButtonStyle()).disabled(hotkeys == Hotkey.defaults)
                    }.padding(rowInsets)
                }
                .frame(maxWidth: .infinity)
                .background(colors.surface, in: RoundedRectangle(cornerRadius: 20))
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .padding(.leading, 14).padding(.trailing, 16).padding(.vertical, 14)
            }
        }
        .productDialog(item: $recording) { action in
            MacHotkeyDialog(session: session, action: action) { recording = nil }
        }
    }
}

struct MacHotkeyDialog: View {
    let session: ClientSession
    let action: HotkeyAction
    let dismiss: () -> Void
    @State private var pressed: Hotkey?
    @State private var error: String?
    @State private var conflict: String?
    @State private var monitor: Any?
    @Environment(\.colorScheme) private var scheme
    private var modifiers: String { L10n.t("{0}、{1} 或 {2}", ["⌃", "⌥", "⌘"]) }
    var body: some View {
        let colors = ProductPalette(scheme: scheme)
        ProductDialog(title: action.title) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.t("请直接按下新的组合键，须包含 {0}，F1–F12 可单独使用", [modifiers]))
                Text(verbatim: (pressed ?? session.preferences.hotkeys[action])?.label ?? L10n.t("未设置"))
                    .frame(maxWidth: .infinity).frame(height: 36).background(colors.surface, in: Capsule())
                    .productFieldOutline(Capsule(), color: colors.outline)
                if let error { Text(verbatim: error).foregroundStyle(colors.danger) }
                if let conflict { Text(verbatim: conflict).foregroundStyle(colors.warning) }
            }
        } actions: {
            if conflict != nil {
                Button(L10n.t("仍然使用")) { apply(pressed, confirmed: true) }.buttonStyle(ProductButtonStyle())
            }
            Button(L10n.t("清除")) { apply(nil) }.buttonStyle(ProductButtonStyle()).disabled(session.preferences.hotkeys[action] == nil)
            Button(L10n.t("取消"), action: dismiss).buttonStyle(ProductButtonStyle())
        }
        .onAppear {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                if event.keyCode == UInt16(kVK_Escape) { return event }
                let flags = event.modifierFlags
                if let hotkey = Hotkey(modifiers: (flags.contains(.control) ? Hotkey.control : 0) | (flags.contains(.option) ? Hotkey.option : 0)
                                       | (flags.contains(.shift) ? Hotkey.shift : 0) | (flags.contains(.command) ? Hotkey.command : 0),
                                       keyCode: Int(event.keyCode)), !event.isARepeat {
                    apply(hotkey)
                }
                return nil
            }
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor) }
            MacHotkeyCenter.shared.resume()
        }
    }
    // 普遍另有用途的组合先提醒，用户点「仍然使用」才保存
    private func apply(_ hotkey: Hotkey?, confirmed: Bool = false) {
        pressed = hotkey
        error = nil
        conflict = nil
        if let hotkey {
            if !hotkey.isValid {
                error = L10n.t("须包含 {0}，F1–F12 可单独使用", [modifiers])
                return
            }
            if let other = session.preferences.hotkeys.first(where: { $0.key != action && $0.value == hotkey }) {
                error = L10n.t("已分配给「{0}」", [other.key.title])
                return
            }
            if !confirmed, let warning = hotkey.conflict {
                conflict = warning
                return
            }
        }
        if MacHotkeyCenter.shared.set(action, hotkey) {
            dismiss()
        } else {
            MacHotkeyCenter.shared.suspend()
            error = L10n.t("注册失败，该组合键已被系统或其它程序占用")
        }
    }
}
#endif
