import AppKit

/// 一个窗口的预览：画面 + 标题。
struct WindowPreviewItem {
    let windowID: CGWindowID
    let title: String
    let image: NSImage
}

/// 悬停应用图标时弹出的窗口缩略图浮层。
/// 只做展示、不接收鼠标事件，避免和 Dock 的悬停判定打架。
final class WindowPreviewController {

    static let shared = WindowPreviewController()

    private var panel: NSPanel?

    var isShowing: Bool { panel?.isVisible ?? false }

    private init() {}

    // MARK: - 抓取

    /// 列出该应用当前在屏上的普通窗口并截图。没有「屏幕录制」权限时返回空。
    static func windows(for pid: pid_t, limit: Int = 3) -> [WindowPreviewItem] {
        guard CGPreflightScreenCaptureAccess() else { return [] }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var result: [WindowPreviewItem] = []
        for info in list {
            guard result.count < limit else { break }
            guard let owner = info[kCGWindowOwnerPID as String] as? Int,
                  owner == Int(pid),
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat,
                  width >= 140, height >= 100,
                  let number = info[kCGWindowNumber as String] as? UInt32,
                  number != 0 else { continue }

            guard let image = capture(windowID: number) else { continue }
            let title = (info[kCGWindowName as String] as? String) ?? ""
            result.append(WindowPreviewItem(windowID: number, title: title, image: image))
        }
        return result
    }

    private static func capture(windowID: CGWindowID) -> NSImage? {
        guard let cgImage = CGWindowListCreateImage(
            .null,
            .optionIncludingWindow,
            windowID,
            [.boundsIgnoreFraming, .bestResolution]
        ) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    // MARK: - 显示

    func show(_ items: [WindowPreviewItem], anchor: NSRect, edge: Settings.Edge, container: NSRect) {
        hide()
        guard !items.isEmpty else { return }

        let view = WindowPreviewView(items: items)
        let size = view.preferredSize
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        view.frame = NSRect(origin: .zero, size: size)
        panel.contentView = view

        var origin: NSPoint
        switch edge {
        case .left:
            // 贴着 Dock 窗口外沿放，避免盖住放大的图标
            origin = NSPoint(x: container.maxX + 10, y: anchor.midY - size.height / 2)
        case .right:
            origin = NSPoint(x: container.minX - size.width - 10, y: anchor.midY - size.height / 2)
        case .bottom:
            origin = NSPoint(x: anchor.midX - size.width / 2, y: container.maxY + 10)
        }

        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }
            ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
            origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - size.height - 8)
        }

        panel.setFrameOrigin(origin)
        panel.orderFront(nil)
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

/// 缩略图内容视图：深色圆角底、等比裁切填满的画面、下方窗口标题。
private final class WindowPreviewView: NSView {

    private let items: [WindowPreviewItem]
    private let thumbSize = NSSize(width: 148, height: 92)
    private let titleHeight: CGFloat = 15
    private let padding: CGFloat = 10
    private let gap: CGFloat = 10

    var preferredSize: NSSize {
        let count = CGFloat(items.count)
        let width = padding * 2 + count * thumbSize.width + max(count - 1, 0) * gap
        let height = padding * 2 + thumbSize.height + titleHeight + 4
        return NSSize(width: width, height: height)
    }

    init(items: [WindowPreviewItem]) {
        self.items = items
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let background = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        NSColor.black.withAlphaComponent(0.74).setFill()
        background.fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        background.lineWidth = 1
        background.stroke()

        for (index, item) in items.enumerated() {
            let x = padding + CGFloat(index) * (thumbSize.width + gap)
            let thumbRect = NSRect(x: x, y: padding, width: thumbSize.width, height: thumbSize.height)

            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: thumbRect, xRadius: 6, yRadius: 6).addClip()
            drawFilling(item.image, in: thumbRect)
            NSGraphicsContext.restoreGraphicsState()

            NSColor.white.withAlphaComponent(0.12).setStroke()
            let border = NSBezierPath(roundedRect: thumbRect, xRadius: 6, yRadius: 6)
            border.lineWidth = 1
            border.stroke()

            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingMiddle
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10),
                .foregroundColor: NSColor.white.withAlphaComponent(0.85),
                .paragraphStyle: paragraph
            ]
            let titleRect = NSRect(
                x: x,
                y: thumbRect.maxY + 4,
                width: thumbSize.width,
                height: titleHeight
            )
            (item.title as NSString).draw(in: titleRect, withAttributes: attributes)
        }
    }

    /// 等比铺满并居中裁切，和系统窗口预览的观感一致。
    private func drawFilling(_ image: NSImage, in rect: NSRect) {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = max(rect.width / size.width, rect.height / size.height)
        let drawn = NSSize(width: size.width * scale, height: size.height * scale)
        let origin = NSPoint(
            x: rect.midX - drawn.width / 2,
            y: rect.midY - drawn.height / 2
        )
        image.draw(
            in: NSRect(origin: origin, size: drawn),
            from: .zero,
            operation: .sourceOver,
            fraction: 1
        )
    }
}
