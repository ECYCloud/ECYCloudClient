#if os(macOS)
import SwiftUI
import ECYCloudKit

@MainActor @Observable final class MacStatusIcon {
    static let shared = MacStatusIcon()
    private(set) var menuBarImage = NSImage(named: "MenuBarIcon")
    private(set) var productLogo = NSImage(named: "ProductLogo")
    @ObservationIgnored private var tint = StatusIconTint.standard
    // 换色源只能取包里的原图：NSApp.applicationIconImage 会被换色后的赋值顶掉
    @ObservationIgnored private let appIcon = NSImage(named: "AppIcon")

    func start(_ session: ClientSession) {
        let next = withObservationTracking { session.statusIconTint } onChange: { [weak self] in
            Task { @MainActor in self?.start(session) }
        }
        guard next != tint else { return }
        tint = next
        menuBarImage = Self.tinted(NSImage(named: "MenuBarIcon"), points: 18, color: next.color)
        productLogo = Self.tinted(NSImage(named: "ProductLogo"), points: 24, color: next.color)
        // 还原程序坞图标只能写 nil，赋回读出来的那张不还原
        NSApp.applicationIconImage = next.color == nil ? nil : Self.tinted(appIcon, points: 256, color: next.color)
    }

    private static func tinted(_ source: NSImage?, points: CGFloat, color: (hue: Double, saturation: Double, lightness: Double)?) -> NSImage? {
        guard let source, let color else { return source }
        let pixels = Int(points * 2)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: pixels * 4, bitsPerPixel: 32),
              let context = NSGraphicsContext(bitmapImageRep: rep), let data = rep.bitmapData else { return source }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        source.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        StatusIconTint.recolor(rgba: data, count: pixels * pixels, color: color)
        // rep 是 2 倍像素，尺寸按点写回，否则菜单栏与程序坞会按像素当点画得过大
        rep.size = NSSize(width: points, height: points)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

// 与 Flutter 桌面版一致：标题栏不显示标题文字；窗口标题不清空，「窗口」菜单与调度中心还要用
struct MacHiddenWindowTitle: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.titleVisibility = .hidden
        }
    }
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct MacStatusLabel: View {
    var body: some View {
        if let image = MacStatusIcon.shared.menuBarImage { Image(nsImage: image).accessibilityLabel("ECY Cloud") }
    }
}
#endif
