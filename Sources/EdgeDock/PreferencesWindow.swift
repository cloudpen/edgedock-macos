import AppKit
import SwiftUI

/// 承载设置面板的窗口控制器。点击菜单栏图标开合，失焦自动收起。
final class PreferencesWindowController: NSWindowController {

    private let store = PreferencesStore.shared

    init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 780),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "EdgeDock 设置"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        super.init(window: panel)

        let hosting = NSHostingView(rootView: PreferencesView(store: store))
        hosting.frame = NSRect(origin: .zero, size: panel.contentLayoutRect.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func toggle() {
        guard let window else { return }
        if window.isVisible {
            window.orderOut(nil)
            return
        }
        store.refresh()
        NSApp.activate(ignoringOtherApps: true)
        position()
        window.makeKeyAndOrderFront(nil)
    }

    /// 在鼠标（即菜单栏图标）下方弹出，并保证整窗落在屏幕内。
    /// 不取状态栏按钮的窗口坐标：该窗口处于系统 UI 的坐标空间，
    /// 其换算结果与屏幕点坐标不同源，位置会偏到屏幕外。
    private func position() {
        guard let window else { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else {
            window.center()
            return
        }

        var frame = window.frame
        let x = mouse.x - frame.width / 2
        let y = mouse.y - frame.height - 8
        frame.origin.x = min(max(x, visible.minX + 10), visible.maxX - frame.width - 10)
        frame.origin.y = min(max(y, visible.minY + 10), visible.maxY - frame.height - 10)
        window.setFrame(frame, display: false)
    }
}
