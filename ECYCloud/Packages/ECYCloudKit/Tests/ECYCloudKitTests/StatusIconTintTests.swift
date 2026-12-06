#if os(macOS)
import Foundation
import Testing
@testable import ECYCloudKit

@MainActor @Suite("托盘与程序坞状态色", .timeLimit(.minutes(1)))
struct StatusIconTintTests {
    private func recolored(_ pixel: [UInt8], _ tint: StatusIconTint) -> [UInt8] {
        var bytes = pixel
        bytes.withUnsafeMutableBufferPointer { StatusIconTint.recolor(rgba: $0.baseAddress!, count: 1, color: tint.color!) }
        return bytes
    }
    private func color(_ pixel: [UInt8]) -> (Double, Double, Double) { (Double(pixel[0]) / 255, Double(pixel[1]) / 255, Double(pixel[2]) / 255) }

    @Test func 主图主色换成标准橙与标准绿() {
        // 明度正好是主图中位明度的蓝色
        let main: [UInt8] = [16, 116, 248, 255]
        #expect(abs(StatusIconTint.hsl(color(main)).2 - StatusIconTint.iconBaseLightness) < 0.005)
        for (tint, expected) in [(StatusIconTint.systemProxy, [255, 149, 0]), (.tun, [52, 199, 89])] as [(StatusIconTint, [Int])] {
            let result = recolored(main, tint)
            for channel in 0..<3 { #expect(abs(Int(result[channel]) - expected[channel]) <= 3) }
            #expect(result[3] == 255)
        }
    }
    @Test func 渐变明暗按原图保留() {
        for source: [UInt8] in [[16, 80, 216, 255], [24, 176, 248, 255]] {
            for tint in [StatusIconTint.systemProxy, .tun] {
                let target = tint.color!, result = color(recolored(source, tint))
                let shifted = StatusIconTint.hsl(color(source)).2 + target.lightness - StatusIconTint.iconBaseLightness
                #expect(abs(StatusIconTint.hsl(result).0 - target.hue) < 3)
                #expect(abs(StatusIconTint.hsl(result).2 - shifted) < 0.01)
            }
        }
    }
    @Test func 白色字形灰色透明与非蓝色像素不动() {
        for source: [UInt8] in [[255, 255, 255, 255], [128, 130, 132, 255], [26, 79, 214, 0], [220, 40, 40, 255]] {
            #expect(recolored(source, .tun) == source)
        }
    }

    private func lease(owner: String = "synthetic-owner") -> TunnelLease {
        TunnelLease(owner: owner, expiresAt: .now.addingTimeInterval(3600), configuration: Data("synthetic-config".utf8))
    }
    @Test func 接管中按TUN优先其次系统代理且改设置重启期间保持原色() async throws {
        let name = "status-tint-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = ClientPreferences(defaults: defaults)
        preferences.tunEnabled = true
        let driver = RecordingTunnelDriver(), value = lease()
        let controller = ConnectionController(driver: driver)
        #expect(StatusIconTint.current(connection: nil, preferences: preferences) == .standard)
        await controller.reconcile(owner: value.owner, expiresAt: value.expiresAt)
        await controller.connect(value)
        #expect(StatusIconTint.current(connection: controller, preferences: preferences) == .standard)
        driver.statusChanged?(.connected)
        #expect(StatusIconTint.current(connection: controller, preferences: preferences) == .tun)
        preferences.tunEnabled = false
        preferences.systemProxy = true
        #expect(StatusIconTint.current(connection: controller, preferences: preferences) == .systemProxy)
        preferences.systemProxy = false
        #expect(StatusIconTint.current(connection: controller, preferences: preferences) == .standard)

        preferences.tunEnabled = true
        driver.suspended = true
        let restart = Task { try await controller.restart(value, takeover: true) }
        while driver.pending == nil { await Task.yield() }
        #expect(controller.state != .connected && controller.restartingTakeover)
        #expect(StatusIconTint.current(connection: controller, preferences: preferences) == .tun)
        driver.pending?.resume(); driver.pending = nil
        driver.statusChanged?(.connected)
        try await restart.value
        #expect(!controller.restartingTakeover)
        #expect(StatusIconTint.current(connection: controller, preferences: preferences) == .tun)

        controller.disconnect()
        #expect(StatusIconTint.current(connection: controller, preferences: preferences) == .standard)
    }
    @Test func 待机重启不算接管() async throws {
        let name = "status-tint-standby-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = ClientPreferences(defaults: defaults)
        preferences.tunEnabled = true
        let driver = RecordingTunnelDriver(), value = lease()
        driver.supportsStandby = true
        let controller = ConnectionController(driver: driver)
        await controller.reconcile(owner: value.owner, expiresAt: value.expiresAt)
        try await controller.prepareStandby(value)
        driver.suspended = true
        let restart = Task { try await controller.restart(value, takeover: false) }
        while driver.pending == nil { await Task.yield() }
        #expect(!controller.restartingTakeover)
        #expect(StatusIconTint.current(connection: controller, preferences: preferences) == .standard)
        driver.pending?.resume(); driver.pending = nil
        try await restart.value
    }
}
#endif
