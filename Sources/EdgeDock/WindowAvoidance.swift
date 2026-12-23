import AppKit
import ApplicationServices

/// 面板形态下，让「普通最大化」的窗口收在面板内沿，而不是被面板遮挡；
/// 真全屏（frame 等于整块屏幕）不处理，交由系统自己的全屏逻辑。
///
/// 坐标约定：内部一律使用 AppKit 坐标（原点左下）。CGWindowList 与 AX 的
/// 原点在左上，读取时统一换算，避免两套坐标混用导致误判。
final class WindowAvoidance {

    static let shared = WindowAvoidance()

    private var timer: Timer?
    private var panelFrameProvider: (() -> NSRect?)?

    private init() {}

    func start(panelFrame: @escaping () -> NSRect?) {
        panelFrameProvider = panelFrame
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.check()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Core

    private func check() {
        guard Settings.shared.mode == .panel, Settings.shared.avoidMaximized else { return }
        guard AXIsProcessTrusted() else { return }
        guard let panel = panelFrameProvider?(), panel.width > 0 else { return }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return }

        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat,
                  let yTop = bounds["Y"] as? CGFloat,
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat,
                  width > 400, height > 250 else { continue }
            if pid == ProcessInfo.processInfo.processIdentifier { continue }

            guard let screen = screen(for: NSPoint(x: x + width / 2, y: yTop + height / 2)) else { continue }
            // CGWindowList 原点左上 → AppKit 原点左下。翻转基准必须是**主屏**高度
            // （CGWindowList 以主屏左上为全局原点），不能用窗口所在屏的高度，
            // 否则外接屏下 y 换算错位，避让判定失效。
            let mainHeight = NSScreen.screens[0].frame.height
            let frame = CGRect(
                x: x,
                y: mainHeight - yTop - height,
                width: width,
                height: height
            )
            guard isMaximized(frame, on: screen), frame.intersects(panel) else { continue }
            // 网页视频全屏的窗口几何与普通最大化完全相同（贴齐 visibleFrame），
            // 但它处于系统全屏，不该被内缩——内缩会让它既非整屏又不贴齐左右，
            // 导致全屏检测失效、EdgeDock 在全屏视频上照常显示。交给系统全屏逻辑。
            guard !AXFullScreenProbe.isFullScreen(pid: pid) else {
                SystemDockController.shared.logEvent("跳过避让：pid=\(pid) 处于系统全屏")
                continue
            }

            let target = avoided(frame, panel: panel)
            guard !target.equalTo(frame) else { continue }
            // 避让后窗口已收进面板内沿，不再满足 isMaximized，故不会重复写入。
            // 用户再次最大化时 frame 回到 visibleFrame，会重新触发避让。
            SystemDockController.shared.logEvent("避让最大化窗口 pid=\(pid) \(frame) -> \(target)")
            apply(target, matching: frame, to: pid, screen: screen)
        }
    }

    private func screen(for pointInTopLeft: NSPoint) -> NSScreen? {
        // CGWindowList 给的是左上坐标，转成左下再判断所在屏幕。
        let mainHeight = NSScreen.screens[0].frame.height
        let bottomLeft = NSPoint(x: pointInTopLeft.x, y: mainHeight - pointInTopLeft.y)
        return NSScreen.screens.first { NSMouseInRect(bottomLeft, $0.frame, false) } ?? NSScreen.screens[0]
    }

    /// 只处理「普通最大化」：窗口贴合 visibleFrame，但不等于整块屏幕。
    private func isMaximized(_ frame: CGRect, on screen: NSScreen) -> Bool {
        let visible = screen.visibleFrame
        let full = screen.frame
        let matchesVisible = abs(frame.minX - visible.minX) <= 6 &&
            abs(frame.minY - visible.minY) <= 6 &&
            abs(frame.width - visible.width) <= 6 &&
            abs(frame.height - visible.height) <= 6
        let isFullScreen = abs(frame.minX - full.minX) <= 6 &&
            abs(frame.minY - full.minY) <= 6 &&
            abs(frame.width - full.width) <= 6 &&
            abs(frame.height - full.height) <= 6
        return matchesVisible && !isFullScreen
    }

    private func avoided(_ frame: CGRect, panel: CGRect) -> CGRect {
        var result = frame
        switch Settings.shared.edge {
        case .left:
            let overlap = panel.maxX - frame.minX
            if overlap > 0 {
                result.origin.x = panel.maxX
                result.size.width -= overlap
            }
        case .right:
            let overlap = frame.maxX - panel.minX
            if overlap > 0 { result.size.width -= overlap }
        case .bottom:
            let overlap = panel.maxY - frame.minY
            if overlap > 0 {
                result.origin.y = panel.maxY
                result.size.height -= overlap
            }
        }
        return result
    }

    // MARK: - Accessibility

    /// target / matching 均为 AppKit（左下）坐标；AX position 原点在左上，读写时换算。
    private func apply(_ target: CGRect, matching matchingFrame: CGRect, to pid: Int32, screen: NSScreen) {
        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement, kAXWindowsAttribute as CFString, &windowsRef
        ) == .success, let windows = windowsRef as? [AXUIElement] else { return }

        // AX position 原点为主屏左上（全局坐标），翻转基准必须是主屏高度。
        let screenHeight = NSScreen.screens[0].frame.height
        for window in windows {
            var positionRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                window, kAXPositionAttribute as CFString, &positionRef
            ) == .success,
            AXUIElementCopyAttributeValue(
                window, kAXSizeAttribute as CFString, &sizeRef
            ) == .success else { continue }

            var positionAX = CGPoint.zero
            var sizeAX = CGSize.zero
            guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &positionAX),
                  AXValueGetValue(sizeRef as! AXValue, .cgSize, &sizeAX) else { continue }

            // AX 左上坐标 → AppKit 左下坐标，与 CGWindowList 识别到的窗口比对
            let current = CGRect(
                x: positionAX.x,
                y: screenHeight - positionAX.y - sizeAX.height,
                width: sizeAX.width,
                height: sizeAX.height
            )
            guard abs(current.minX - matchingFrame.minX) <= 8,
                  abs(current.minY - matchingFrame.minY) <= 8,
                  abs(current.width - matchingFrame.width) <= 8 else { continue }

            var newPosition = CGPoint(x: target.minX, y: screenHeight - target.maxY)
            var newSize = CGSize(width: target.width, height: target.height)
            guard let positionValue = AXValueCreate(.cgPoint, &newPosition),
                  let sizeValue = AXValueCreate(.cgSize, &newSize) else { continue }

            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
            break
        }
    }
}
