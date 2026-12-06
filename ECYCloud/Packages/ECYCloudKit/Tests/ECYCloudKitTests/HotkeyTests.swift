#if os(macOS)
import Foundation
import Testing
@testable import ECYCloudKit

@MainActor @Suite struct HotkeyTests {
    @Test func 默认预置键位且清除后落盘原样读回() throws {
        let name = "hotkey-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = ClientPreferences(defaults: defaults)
        #expect(preferences.hotkeys == Hotkey.defaults)
        #expect(preferences.hotkeysGlobal)
        #expect(Hotkey.defaults.count == HotkeyAction.allCases.count && Set(Hotkey.defaults.values.map(\.label)).count == HotkeyAction.allCases.count)
        #expect(Hotkey.defaults[.toggleConnection]?.label == "⌃⌥⇧C" && Hotkey.defaults[.tun]?.label == "⌃⌥⇧T" && Hotkey.defaults[.modeRule]?.label == "⌃⌥⇧F")
        #expect(Hotkey.defaults.values.allSatisfy { $0.isValid })
        let hotkey = try #require(Hotkey(modifiers: Hotkey.control | Hotkey.option, keyCode: 40))
        preferences.hotkeys = [.toggleConnection: hotkey]
        preferences.hotkeysGlobal = false
        let restored = ClientPreferences(defaults: defaults)
        #expect(restored.hotkeys == [.toggleConnection: hotkey])
        #expect(!restored.hotkeysGlobal)
        #expect(hotkey.label == "⌃⌥K")
    }
    @Test func 普遍另有用途的组合给出提醒而预设键位不提醒() throws {
        #expect(try #require(Hotkey(modifiers: 0, keyCode: 96)).conflict != nil)
        #expect(try #require(Hotkey(modifiers: Hotkey.command, keyCode: 8)).conflict != nil)
        #expect(try #require(Hotkey(modifiers: Hotkey.option, keyCode: 0)).conflict != nil)
        #expect(Hotkey.defaults.values.allSatisfy { $0.conflict == nil })
    }
    @Test func 字母数字键必须带修饰键而功能键可单独使用() throws {
        #expect(try #require(Hotkey(modifiers: 0, keyCode: 0)).isValid == false)
        #expect(try #require(Hotkey(modifiers: Hotkey.shift, keyCode: 0)).isValid == false)
        #expect(try #require(Hotkey(modifiers: Hotkey.command, keyCode: 0)).isValid)
        #expect(try #require(Hotkey(modifiers: 0, keyCode: 101)).isValid)
        #expect(Hotkey(modifiers: Hotkey.control, keyCode: 53) == nil)
    }
    @Test func 读盘时丢弃无效键位且同一键位只留给先出现的动作() {
        let hotkeys = Hotkey.decode([
            "toggle": [1, 0], "tun": [1, 0], "system_proxy": [0, 0], "mode_rule": [1, 53], "mode_global": "ctrl+g", "unknown": [1, 1],
        ])
        #expect(Array(hotkeys.keys) == [.toggleConnection])
    }
}
#endif
