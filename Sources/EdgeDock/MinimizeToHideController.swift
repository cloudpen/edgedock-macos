import AppKit
import ApplicationServices
import CoreGraphics

/// 点击窗口「最小化」按钮时改为隐藏整个应用（等价 Command+H），避免窗口缩回程序坞的动画。
///
/// 原理：CGEventTap 在鼠标按下阶段拦截点击，判断坐标是否落在窗口的最小化按钮上。
/// 命中则吞掉事件并直接 hide()——窗口根本收不到点击，因此不会启动缩小动画。
/// 另用 AX 通知兜底，处理 Command+M 这类不走鼠标点击的最小化路径。
final class MinimizeToHideController {

    static let shared = MinimizeToHideController()

    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var observers: [pid_t: AXObserver] = [:]
    private var workspaceTokens: [NSObjectProtocol] = []
    /// 吞掉按下事件后，短时间内紧跟的抬起事件也要吞掉，避免落到应用上。
    private var swallowMouseUpDeadline: Date?
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private var targetEnabled = false
    private var isInstalled = false

    // MARK: - 开关

    /// 设置面板切换时调用；未获辅助功能权限时先记下目标，待授权后自动生效。
    func sync(enabled: Bool) {
        targetEnabled = enabled
        applyIfPossible()
    }

    /// 辅助功能授权状态变化后由 AppDelegate 调用，重试安装。
    func applyIfPossible() {
        if targetEnabled && AXIsProcessTrusted() {
            if !isInstalled { install() }
        } else if isInstalled {
            uninstall()
        }
    }

    private func install() {
        installEventTap()
        registerObservers()

        let nc = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(
            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                           object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.register(app)
            }
        )
        workspaceTokens.append(
            nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                           object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.unregister(app.processIdentifier)
            }
        )
        isInstalled = true
        mlog("已启用（鼠标拦截 + AX通知兜底）")
    }

    private func uninstall() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = tapSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            tapSource = nil
        }
        eventTap = nil
        for (pid, obs) in observers {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
            _ = pid
        }
        observers.removeAll()
        let center = NSWorkspace.shared.notificationCenter
        workspaceTokens.forEach { center.removeObserver($0) }
        workspaceTokens.removeAll()
        swallowMouseUpDeadline = nil
        isInstalled = false
        mlog("已停用")
    }

    // MARK: - 事件拦截

    private func installEventTap() {
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) |
                                (1 << CGEventType.leftMouseUp.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: minimizeEventCallback, userInfo: userInfo) else {
            mlog("ERROR: CGEventTap 创建失败")
            return
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    fileprivate func handle(event: CGEvent, type: CGEventType) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseDown {
            let point = event.location
            if let (pid, hit) = windowOwner(at: point),
               pid != ownPID,
               isMinimizeButtonHit(pid: pid, hitElement: hit, point: point) {
                swallowMouseUpDeadline = Date().addingTimeInterval(0.5)
                NSRunningApplication(processIdentifier: pid)?.hide()
                mlog("pid=\(pid) 拦截最小化点击 → 隐藏")
                return nil // 吞掉按下，窗口不会收到点击，也就不会触发缩小动画
            }
        } else if type == .leftMouseUp {
            if let deadline = swallowMouseUpDeadline {
                swallowMouseUpDeadline = nil
                if Date() < deadline { return nil }
            }
        }
        return Unmanaged.passUnretained(event)
    }

    // MARK: - AX 通知兜底（Command+M 等键盘路径）

    private func registerObservers() {
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            register(app)
        }
    }

    private func register(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != ownPID, observers[pid] == nil else { return }

        var observer: AXObserver?
        guard AXObserverCreate(pid, minimizeNotifyCallback, &observer) == .success,
              let obs = observer else { return }

        let appElement = AXUIElementCreateApplication(pid)
        let refcon = UnsafeMutableRawPointer(bitPattern: Int(pid))
        guard AXObserverAddNotification(obs, appElement,
                                        kAXWindowMiniaturizedNotification as CFString,
                                        refcon) == .success else { return }

        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observers[pid] = obs
    }

    private func unregister(_ pid: pid_t) {
        guard let obs = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
    }

    // MARK: - 命中判断

    /// 返回屏幕点上最顶层普通窗口所属进程，及其位置下的 AX 元素。
    private func windowOwner(at point: CGPoint) -> (pid_t, AXUIElement?)? {
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in infos {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t else { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: Any],
                  let x = b["X"] as? CGFloat, let y = b["Y"] as? CGFloat,
                  let w = b["Width"] as? CGFloat, let h = b["Height"] as? CGFloat else { continue }
            let frame = CGRect(x: x, y: y, width: w, height: h)
            guard frame.contains(point) else { continue }
            // 最小化按钮总在窗口左上角一小块区域内，先做粗筛，
            // 避免每次点击都对整个窗口列表做昂贵的 AX 查询。
            guard point.x - frame.minX < 80, point.y - frame.minY < 60 else { return nil }

            let appEl = AXUIElementCreateApplication(pid)
            var hit: AXUIElement?
            AXUIElementCopyElementAtPosition(appEl, Float(point.x), Float(point.y), &hit)
            return (pid, hit)
        }
        return nil
    }

    /// 点击是否落在某个窗口的最小化按钮（黄灯）上。
    private func isMinimizeButtonHit(pid: pid_t, hitElement: AXUIElement?, point: CGPoint) -> Bool {
        let appEl = AXUIElementCreateApplication(pid)

        // 首选：位置下的 AX 元素本身就是最小化按钮
        if let hitElement, axString(hitElement, kAXSubroleAttribute) == "AXMinimizeButton" {
            return true
        }

        // 回退：遍历窗口，直接读最小化按钮的 frame 判断
        guard let windows = axArray(appEl, kAXWindowsAttribute) else { return false }
        for win in windows {
            guard let btn = axElement(win, "AXMiniaturizeButton"),
                  let p = axPointValue(btn, kAXPositionAttribute),
                  let sz = axSizeValue(btn, kAXSizeAttribute) else { continue }
            let frame = CGRect(origin: p, size: sz).insetBy(dx: -2, dy: -2)
            if frame.contains(point) { return true }
        }
        return false
    }

    // MARK: - AX 工具

    private func axString(_ el: AXUIElement, _ attr: String) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return "" }
        return ref as? String ?? ""
    }

    private func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private func axArray(_ el: AXUIElement, _ attr: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? [AXUIElement]
    }

    private func axPointValue(_ el: AXUIElement, _ attr: String) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let value = ref as! AXValue
        guard AXValueGetType(value) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    private func axSizeValue(_ el: AXUIElement, _ attr: String) -> CGSize? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let value = ref as! AXValue
        guard AXValueGetType(value) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }

    // MARK: - 日志

    fileprivate func mlog(_ message: String) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(df.string(from: Date())) \(message)\n"
        let dir = NSHomeDirectory() + "/Library/Logs/EdgeDock"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/minimize-to-hide.log"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
            handle.closeFile()
        } else {
            try? line.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - C 回调

private let minimizeEventCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<MinimizeToHideController>.fromOpaque(refcon).takeUnretainedValue()
    return controller.handle(event: event, type: type)
}

private let minimizeNotifyCallback: AXObserverCallback = { _, window, _, refcon in
    guard let refcon else { return }
    let pid = pid_t(Int(bitPattern: refcon))
    AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    NSRunningApplication(processIdentifier: pid)?.hide()
    MinimizeToHideController.shared.mlog("pid=\(pid) AX通知：最小化 → 隐藏")
}
