#if os(macOS)
import Foundation

public enum HotkeyAction: String, CaseIterable, Identifiable, Sendable {
    case toggleConnection = "toggle", systemProxy = "system_proxy", tun, modeRule = "mode_rule", modeGlobal = "mode_global",
         modeDirect = "mode_direct", window
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .toggleConnection: L10n.t("连接 / 断开连接")
        case .systemProxy: L10n.t("开启 / 关闭系统代理")
        case .tun: L10n.t("开启 / 关闭 TUN 模式")
        case .modeRule: L10n.t("切换到规则模式")
        case .modeGlobal: L10n.t("切换到全局模式")
        case .modeDirect: L10n.t("切换到直连模式")
        case .window: L10n.t("显示 / 隐藏主界面")
        }
    }
}

public struct Hotkey: Equatable, Sendable {
    public static let control = 1, option = 2, shift = 4, command = 8
    // 键为 macOS 虚拟键码；可用按键与 Flutter 端 hotkey.dart 的 HotkeyKey 相同
    public static let keyNames: [Int: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
        16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
        30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
        45: "N", 46: "M", 47: ".", 49: "Space", 50: "`", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 103: "F11",
        109: "F10", 111: "F12", 115: "Home", 116: "PgUp", 117: "Delete", 118: "F4", 119: "End", 120: "F2", 121: "PgDn", 122: "F1",
        123: "←", 124: "→", 125: "↓", 126: "↑",
    ]
    private static let functionKeys: Set<Int> = [96, 97, 98, 99, 100, 101, 103, 109, 111, 118, 120, 122]
    public let modifiers: Int
    public let keyCode: Int
    public init?(modifiers: Int, keyCode: Int) {
        guard Self.keyNames[keyCode] != nil else { return nil }
        self.modifiers = modifiers & 15
        self.keyCode = keyCode
    }
    // 不带 ⌃ / ⌥ / ⌘ 的字母数字键全局注册后，这个键在任何程序里都打不出字
    public var isValid: Bool { modifiers & (Self.control | Self.option | Self.command) != 0 || Self.functionKeys.contains(keyCode) }
    // 与 Flutter hotkey.dart 的 Hotkey.defaults 相同：⌃⌥⇧ 加 C / P / T / F / G / D / O
    public static let defaults: [HotkeyAction: Hotkey] = Dictionary(uniqueKeysWithValues: zip(
        HotkeyAction.allCases, [8, 35, 17, 3, 5, 2, 31].map { Hotkey(modifiers: control | option | shift, keyCode: $0)! }))
    /// 这类组合键普遍另有用途时返回提示，与 Flutter 端 Hotkey.conflict 的 macOS 分支一致
    public var conflict: String? {
        let control = modifiers & Self.control != 0, option = modifiers & Self.option != 0, command = modifiers & Self.command != 0
        if modifiers == 0 { return L10n.t("单独的 F 键在多数软件里有各自功能（如 F5 刷新、F11 全屏），全局生效时会被本客户端截走") }
        if command && !control { return L10n.t("⌘ 组合键是各软件最常用的快捷键（如复制、保存、新建标签页），全局生效时会被本客户端截走") }
        if !control && !command { return L10n.t("⌥ 组合键用于输入特殊字符，全局生效时这些字符将无法输入") }
        if control && !option && !command { return L10n.t("⌃ 组合键用于终端和文本编辑（如 ⌃A、⌃E），全局生效时会被本客户端截走") }
        return nil
    }
    public var label: String {
        (modifiers & Self.control != 0 ? "⌃" : "") + (modifiers & Self.option != 0 ? "⌥" : "") + (modifiers & Self.shift != 0 ? "⇧" : "")
            + (modifiers & Self.command != 0 ? "⌘" : "") + Self.keyNames[keyCode]!
    }
    static func decode(_ stored: [String: Any]) -> [HotkeyAction: Hotkey] {
        var hotkeys: [HotkeyAction: Hotkey] = [:]
        for action in HotkeyAction.allCases {
            guard let pair = stored[action.rawValue] as? [Int], pair.count == 2, let hotkey = Hotkey(modifiers: pair[0], keyCode: pair[1]),
                  hotkey.isValid, !hotkeys.values.contains(hotkey) else { continue }
            hotkeys[action] = hotkey
        }
        return hotkeys
    }
    static func encode(_ hotkeys: [HotkeyAction: Hotkey]) -> [String: [Int]] {
        Dictionary(uniqueKeysWithValues: hotkeys.map { ($0.key.rawValue, [$0.value.modifiers, $0.value.keyCode]) })
    }
}
#endif
