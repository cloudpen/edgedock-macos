import AppKit
import ApplicationServices

/// Cmd+Tab 切换器的浮层：沿用 EdgeDock 的深色圆角 + 细白描边风格，
/// 图标取自系统应用图标，与 Dock 上的图标来源一致。
final class SwitcherPanel {

    private let panel: NSPanel
    private let view = SwitcherView()

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 190),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // 高于全屏应用窗口；配合 .fullScreenAuxiliary 才能在原生全屏 Space 里显示。
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.contentView = view
    }

    func show(
        apps: [NSRunningApplication],
        selection: Int,
        windows: [AXUIElement],
        windowSelection: Int,
        onSelectApp: @escaping (Int) -> Void,
        onSelectWindow: @escaping (Int) -> Void,
        onCommit: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        view.apps = apps
        view.selection = selection
        view.windows = windows
        view.windowSelection = windowSelection
        view.onSelectApp = onSelectApp
        view.onSelectWindow = onSelectWindow
        view.onCommit = onCommit
        view.onCancel = onCancel

        let size = view.preferredSize
        panel.setContentSize(size)

        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.midY - size.height / 2 + frame.height * 0.08
        )
        panel.setFrameOrigin(origin)
        panel.orderFront(nil)
    }

    func hide() {
        panel.orderOut(nil)
    }
}

/// 切换器内容视图。isFlipped 让布局从上往下排，省去频繁换算。
private final class SwitcherView: NSView {

    var apps: [NSRunningApplication] = [] {
        didSet { iconCache.removeAll(); needsDisplay = true }
    }
    var selection = 0 { didSet { needsDisplay = true } }
    var windows: [AXUIElement] = [] { didSet { needsDisplay = true } }
    var windowSelection = 0 { didSet { needsDisplay = true } }

    var onSelectApp: ((Int) -> Void)?
    var onSelectWindow: ((Int) -> Void)?
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    private var iconCache: [pid_t: NSImage] = [:]
    private var hoveredApp: Int?
    private var hoveredWindow: Int?

    private let cellWidth: CGFloat = 92
    private let iconSize: CGFloat = 68
    private let topInset: CGFloat = 14
    private let windowRowHeight: CGFloat = 22
    private let nameHeight: CGFloat = 20
    private let bottomInset: CGFloat = 16
    private let gap: CGFloat = 10

    override var isFlipped: Bool { true }

    var preferredSize: NSSize {
        let count = max(apps.count, 1)
        let width = min(
            CGFloat(count) * cellWidth + topInset * 2,
            (NSScreen.main?.frame.width ?? 1440) - 80
        )
        let height = topInset + windowRowHeight + gap + iconSize + 8 + nameHeight + bottomInset
        return NSSize(width: width, height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self, userInfo: nil
        ))
    }

    // MARK: - 布局

    private var appStartX: CGFloat {
        let total = CGFloat(apps.count) * cellWidth
        return max(topInset, (bounds.width - total) / 2)
    }

    private var iconTop: CGFloat { topInset + windowRowHeight + gap }

    private func appRect(at index: Int) -> NSRect {
        NSRect(
            x: appStartX + CGFloat(index) * cellWidth + (cellWidth - iconSize) / 2,
            y: iconTop,
            width: iconSize,
            height: iconSize
        )
    }

    private var windowRowRect: NSRect {
        NSRect(x: topInset, y: topInset, width: bounds.width - topInset * 2, height: windowRowHeight)
    }

    private func windowRect(at index: Int) -> NSRect {
        let titles = windows.map { Self.title(for: $0) as NSString }
        let widths = titles.map { min(max($0.size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 11)
        ]).width + 20, 60), 200) }
        let total = widths.reduce(0, +) + CGFloat(max(widths.count - 1, 0)) * 6
        var x = windowRowRect.midX - total / 2
        for (i, width) in widths.enumerated() {
            let rect = NSRect(x: x, y: windowRowRect.minY, width: width, height: windowRowHeight)
            if i == index { return rect }
            x += width + 6
        }
        return .zero
    }

    private func appIndex(at point: NSPoint) -> Int? {
        for index in apps.indices where appRect(at: index).insetBy(dx: -10, dy: -10).contains(point) {
            return index
        }
        return nil
    }

    private func indexOfWindow(at point: NSPoint) -> Int? {
        for index in windows.indices where windowRect(at: index).contains(point) {
            return index
        }
        return nil
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        let background = NSBezierPath(roundedRect: bounds, xRadius: 18, yRadius: 18)
        NSColor.black.withAlphaComponent(0.82).setFill()
        background.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        background.lineWidth = 1
        background.stroke()

        // 窗口标题行：只在选中应用有多个窗口时显示。
        if windows.count > 1 {
            for index in windows.indices {
                let rect = windowRect(at: index)
                let active = index == windowSelection
                let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
                (active ? NSColor.white.withAlphaComponent(0.22) : NSColor.white.withAlphaComponent(0.06)).setFill()
                path.fill()

                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                let title = Self.title(for: windows[index])
                (title as NSString).draw(
                    in: NSRect(x: rect.minX + 8, y: rect.minY + 4, width: rect.width - 16, height: 14),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 11, weight: active ? .medium : .regular),
                        .foregroundColor: NSColor.white.withAlphaComponent(active ? 0.95 : 0.6),
                        .paragraphStyle: paragraph
                    ]
                )
            }
        }

        let nameY = iconTop + iconSize + 8
        for (index, app) in apps.enumerated() {
            let rect = appRect(at: index)
            let active = index == selection

            if active {
                let highlight = NSBezierPath(
                    roundedRect: rect.insetBy(dx: -8, dy: -8), xRadius: 14, yRadius: 14
                )
                NSColor.white.withAlphaComponent(0.20).setFill()
                highlight.fill()
                NSColor.white.withAlphaComponent(0.5).setStroke()
                highlight.lineWidth = 1.2
                highlight.stroke()
            }

            let icon = icon(for: app)
            icon.draw(in: rect)

            if active {
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                let name = app.localizedName ?? "应用"
                (name as NSString).draw(
                    in: NSRect(x: rect.minX - 26, y: nameY, width: rect.width + 52, height: nameHeight),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                        .foregroundColor: NSColor.white,
                        .paragraphStyle: paragraph
                    ]
                )
            }
        }
    }

    private func icon(for app: NSRunningApplication) -> NSImage {
        if let cached = iconCache[app.processIdentifier] { return cached }
        let image = app.icon ?? NSWorkspace.shared.icon(forFile: app.bundleURL?.path ?? "")
        image.size = NSSize(width: iconSize, height: iconSize)
        iconCache[app.processIdentifier] = image
        return image
    }

    private static func title(for window: AXUIElement) -> String {
        AppSwitcherController.windowTitle(window)
    }

    // MARK: - 鼠标

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let app = appIndex(at: point)
        let window = app == nil ? indexOfWindow(at: point) : nil
        if app != hoveredApp || window != hoveredWindow {
            hoveredApp = app
            hoveredWindow = window
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let window = indexOfWindow(at: point) {
            onSelectWindow?(window)
            return
        }
        guard let index = appIndex(at: point) else {
            onCancel?()
            return
        }
        onSelectApp?(index)
        if event.clickCount >= 2 { onCommit?() }
    }
}
