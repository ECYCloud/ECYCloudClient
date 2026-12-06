#if os(macOS)
import Foundation

/// 托盘与程序坞的状态色，与 connection_controller.dart 的 _syncTray 同口径：接管中（含改设置重启期间）TUN 优先，其次系统代理
public enum StatusIconTint: Equatable, Sendable {
    case standard, systemProxy, tun

    @MainActor public static func current(connection: ConnectionController?, preferences: ClientPreferences) -> StatusIconTint {
        guard let connection, connection.state == .connected || connection.restartingTakeover else { return .standard }
        if preferences.tunEnabled { return .tun }
        return preferences.systemProxy ? .systemProxy : .standard
    }

    // 标准橙 #FF9500（系统代理）与标准绿 #34C759（TUN），与 Flutter 各端一致
    public var color: (hue: Double, saturation: Double, lightness: Double)? {
        switch self {
        case .standard: nil
        case .systemProxy: Self.hsl((1, 0x95 / 255.0, 0))
        case .tun: Self.hsl((0x34 / 255.0, 0xC7 / 255.0, 0x59 / 255.0))
        }
    }

    // 主图蓝色的中位明度：明度按它平移，原图渐变保留，主色正好落在标准色上
    static let iconBaseLightness = 0.516

    /// 与 Flutter 桌面版同一套换色：只改蓝色系像素，换成标准色的色相与饱和度
    public static func recolor(rgba pixels: UnsafeMutablePointer<UInt8>, count: Int,
                               color: (hue: Double, saturation: Double, lightness: Double)) {
        for index in 0..<count {
            let pixel = pixels + index * 4
            if pixel[3] == 0 { continue }
            let (sourceHue, saturation, lightness) = hsl((Double(pixel[0]) / 255, Double(pixel[1]) / 255, Double(pixel[2]) / 255))
            if saturation <= 0.12 || sourceHue < 170 || sourceHue > 270 { continue }
            let (red, green, blue) = rgb(color.hue, color.saturation, min(max(lightness + color.lightness - iconBaseLightness, 0), 1))
            pixel[0] = UInt8((red * 255).rounded())
            pixel[1] = UInt8((green * 255).rounded())
            pixel[2] = UInt8((blue * 255).rounded())
        }
    }

    static func hsl(_ color: (Double, Double, Double)) -> (Double, Double, Double) {
        let high = max(color.0, color.1, color.2), low = min(color.0, color.1, color.2)
        let lightness = (high + low) / 2
        if high == low { return (0, 0, lightness) }
        let delta = high - low
        let saturation = lightness > 0.5 ? delta / (2 - high - low) : delta / (high + low)
        let hue: Double
        if high == color.0 { hue = (color.1 - color.2) / delta + (color.1 < color.2 ? 6 : 0) }
        else if high == color.1 { hue = (color.2 - color.0) / delta + 2 }
        else { hue = (color.0 - color.1) / delta + 4 }
        return (hue * 60, saturation, lightness)
    }

    static func rgb(_ hue: Double, _ saturation: Double, _ lightness: Double) -> (Double, Double, Double) {
        let q = lightness < 0.5 ? lightness * (1 + saturation) : lightness + saturation - lightness * saturation
        let p = 2 * lightness - q
        func channel(_ offset: Double) -> Double {
            var t = offset
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6 * t }
            if t < 0.5 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6 }
            return p
        }
        let k = hue / 360
        return (channel(k + 1.0 / 3.0), channel(k), channel(k - 1.0 / 3.0))
    }
}

public extension ClientSession {
    var statusIconTint: StatusIconTint { StatusIconTint.current(connection: connection, preferences: preferences) }
}
#endif
