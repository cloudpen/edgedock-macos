import AppKit
import ApplicationServices

/// 通过辅助功能读取某个进程的窗口是否处于系统全屏。
///
/// 为什么需要它：网页视频全屏（Safari/Chrome 的 HTML5 元素全屏）与普通最大化
/// 在 CGWindowList 里几何完全相同——都是贴齐 visibleFrame 的 (0,33,W,923)。
/// 单看坐标分不开，必须问系统这个窗口自己是不是全屏。AXFullScreen 属性即为
/// macOS 标记原生/元素全屏的标志位，实测可读（普通最大化返回 0）。
enum AXFullScreenProbe {

    /// 该 pid 是否有任一窗口处于全屏。未授予辅助功能时返回 false（退化为原有行为）。
    static func isFullScreen(pid: Int32) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            app, kAXWindowsAttribute as CFString, &windowsRef
        ) == .success, let windows = windowsRef as? [AXUIElement] else { return false }

        for window in windows {
            var fullRef: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(
                window, "AXFullScreen" as CFString, &fullRef
            )
            guard status == .success, let value = fullRef else { continue }
            // AX 返回的通常是 CFBoolean，桥接为 NSNumber；兼容直接 Bool。
            let flag: Bool
            if let number = value as? NSNumber {
                flag = number.boolValue
            } else if let bool = value as? Bool {
                flag = bool
            } else {
                flag = false
            }
            if flag { return true }
        }
        return false
    }
}
