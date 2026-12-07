import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - 窗口按钮动画控制器
//
// 接管标题栏红/黄/绿按钮与 Cmd+W/Q/M，在窗口关闭/隐藏前截取最后一帧，
// 用 WindowEffectEngine 播放 Vacuum（消失）；应用从隐藏恢复时播放 Glint（出现）。
//
// 与 MinimizeToHideController 互斥：本控制器启用时，黄灯由本控制器按「最小化改为隐藏」处理；
// 关闭时把黄灯交还给 MinimizeToHideController。这样全局始终只有一个鼠标 tap。

final class WindowAnimationController {

    static let shared = WindowAnimationController()

    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var workspaceTokens: [NSObjectProtocol] = []
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private var targetEnabled = false
    private var isInstalled = false
    /// 被本控制器隐藏的应用 pid，用于在其重新激活（点 Dock 图标恢复）时播放 Glint。
    private var hiddenPIDs: Set<pid_t> = []

    /// 事件拦截线程侧状态（用锁保护，C 回调可能并发）。
    private let stateLock = NSLock()
    private var holding = false
    private var heldEvents: [CGEvent] = []
    private var holdStarted: CFAbsoluteTime = 0
    private var generation = 0
    private var swallowMouseUpDeadline: Date?

    private static let repostTag: Int64 = 0x45444F58 // "EDOX"

    // MARK: - 开关

    func sync(enabled: Bool) {
        targetEnabled = enabled
        applyIfPossible()
    }

    func applyIfPossible() {
        // 动画需要辅助功能（拦截）+ 屏幕录制（截屏）。屏幕录制未授权时仍可安装拦截，
        // 只是截屏返回 nil、动画退化为占位卡片，不影响原有关闭/隐藏动作。
        if targetEnabled && AXIsProcessTrusted() {
            if !isInstalled { install() }
        } else if isInstalled {
            uninstall()
        }
    }

    var isActive: Bool { isInstalled }

    /// 统一同步三色按钮处理器：动画开启时接管，否则交还「最小化改为隐藏」。
    /// AppDelegate 启动/授权变化与偏好面板开关都调用这里，保证两控制器互斥。
    static func syncHandlers() {
        let animationOn = Settings.shared.windowAnimation
        shared.sync(enabled: animationOn)
        MinimizeToHideController.shared.sync(enabled: Settings.shared.minimizeToHide && !animationOn)
    }

    private func install() {
        installEventTap()
        let nc = NSWorkspace.shared.notificationCenter
        // 点 Dock 图标恢复隐藏应用会触发「激活」。只对我们自己隐藏过的应用播放 Glint，
        // 避免每次切换应用都播。didUnhideApplicationNotification 对 Dock 点击不可靠，故用激活通知。
        workspaceTokens.append(
            nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                           object: nil, queue: .main) { [weak self] note in
                guard let self,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != self.ownPID else { return }
                let pid = app.processIdentifier
                self.stateLock.lock()
                let wasHidden = self.hiddenPIDs.remove(pid) != nil
                self.stateLock.unlock()
                if wasHidden && !app.isHidden { self.playGlint(for: app) }
            }
        )
        isInstalled = true
        WindowEffectEngine.shared.prepare()
        log("已启用（三色按钮 + 快捷键动画；屏幕录制=\(WindowEffectEngine.hasCapturePermission ? "已授权" : "未授权")）")
    }

    private func uninstall() {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source = tapSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            tapSource = nil
        }
        eventTap = nil
        let center = NSWorkspace.shared.notificationCenter
        workspaceTokens.forEach { center.removeObserver($0) }
        workspaceTokens.removeAll()
        releaseAll()
        isInstalled = false
        log("已停用")
    }

    // MARK: - 事件拦截

    private func installEventTap() {
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) |
                                (1 << CGEventType.keyUp.rawValue) |
                                (1 << CGEventType.leftMouseDown.rawValue) |
                                (1 << CGEventType.leftMouseUp.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: animationEventCallback, userInfo: userInfo) else {
            log("ERROR: CGEventTap 创建失败")
            return
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    fileprivate func handle(event: CGEvent, type: CGEventType) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            releaseAll()
            return pass
        }
        // 自己重投的事件直接放行，避免重复拦截。
        if event.getIntegerValueField(.eventSourceUserData) == Self.repostTag { return pass }

        // 扣住事件期间，后续事件排队保序；0.4s 兜底释放，绝不长期扣留输入。
        stateLock.lock()
        if holding {
            if CFAbsoluteTimeGetCurrent() - holdStarted > 0.4 {
                stateLock.unlock()
                releaseAll()
                return pass
            }
            if let copy = event.copy() { heldEvents.append(copy) }
            stateLock.unlock()
            return nil
        }
        stateLock.unlock()

        switch type {
        case .leftMouseDown:
            return handleMouseDown(event: event, pass: pass)
        case .leftMouseUp:
            stateLock.lock()
            let shouldSwallow = swallowMouseUpDeadline.map { Date() < $0 } ?? false
            stateLock.unlock()
            if shouldSwallow {
                stateLock.lock(); swallowMouseUpDeadline = nil; stateLock.unlock()
                return nil
            }
            return pass
        case .keyDown:
            return handleKeyDown(event: event, pass: pass)
        default:
            return pass
        }
    }

    private func handleMouseDown(event: CGEvent, pass: Unmanaged<CGEvent>) -> Unmanaged<CGEvent>? {
        let point = event.location
        guard let owner = windowOwner(at: point), owner.0 != ownPID else { return pass }
        let (pid, windowID, hit) = owner
        guard let button = trafficButton(at: point, hitElement: hit, pid: pid) else { return pass }

        switch button {
        case .minimize:
            // 黄灯：若开启「最小化改为隐藏」则吞事件并隐藏；否则交还系统（不吞）。
            if Settings.shared.minimizeToHide {
                stateLock.lock(); swallowMouseUpDeadline = Date().addingTimeInterval(0.5); stateLock.unlock()
                stateLock.lock(); hiddenPIDs.insert(pid); stateLock.unlock()
                playDisappear(pid: pid, windowID: windowID, point: point) {
                    NSRunningApplication(processIdentifier: pid)?.hide()
                }
                log("黄灯 pid=\(pid) → Vacuum + 隐藏")
                return nil
            }
            // 原生最小化：截屏 + 动画，放行事件（最小化的缩回动画由系统绘制，我们盖住它）。
            playBeforeNative(windowID: windowID, point: point)
            return pass

        case .close, .zoom:
            // 红灯/绿灯：扣住点击 → 截屏 → 播放动画首帧 → 放行事件让系统真正关闭/切换全屏。
            // 必须扣住事件，否则窗口在截屏完成前就关闭，动画会落在空屏幕上。
            log("\(button == .close ? "红灯" : "绿灯") pid=\(pid) → 扣住截屏")
            hold(event) { [weak self] done in
                guard let self else { done(); return }
                self.playBeforeNative(windowID: windowID, point: point) {
                    done()
                }
            }
            return nil
        }
    }

    private func handleKeyDown(event: CGEvent, pass: Unmanaged<CGEvent>) -> Unmanaged<CGEvent>? {
        guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return pass }
        let flags = event.flags
        guard flags.contains(.maskCommand), !flags.contains(.maskControl), !flags.contains(.maskAlternate) else { return pass }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let isMinimize = (code == 46 && !flags.contains(.maskShift))
        let isClose = (code == 13)
        guard isMinimize || isClose else { return pass }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ownPID,
              let windowID = frontWindowID(pid: front.processIdentifier) else { return pass }

        let point = CGPoint(x: NSEvent.mouseLocation.x,
                            y: EffectGeometry.primaryHeight - NSEvent.mouseLocation.y)
        if isMinimize && Settings.shared.minimizeToHide {
            // Cmd+M 也改为隐藏。
            stateLock.lock(); hiddenPIDs.insert(front.processIdentifier); stateLock.unlock()
            hold(event) { [weak self] done in
                self?.playDisappear(pid: front.processIdentifier, windowID: windowID, point: point) {
                    front.hide()
                    done()
                }
            }
            return nil
        }
        // Cmd+W / 原生 Cmd+M：截屏 + 动画后放行。
        hold(event) { [weak self] done in
            self?.playBeforeNative(windowID: windowID, point: point, completion: done)
        }
        return nil
    }

    // MARK: - 动画调度

    /// 截屏 → 启动 Vacuum 覆盖层 → 执行动作（隐藏）。
    private func playDisappear(pid: pid_t, windowID: CGWindowID, point: CGPoint, action: @escaping () -> Void) {
        let frame = frameForWindow(windowID) ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { action(); return }
            let image = await WindowEffectEngine.shared.capture(windowID: windowID)
            let texture = image.flatMap { WindowEffectEngine.shared.texture(from: $0) }
            await MainActor.run {
                let job = WindowEffectJob(effect: .vacuum, frame: frame, texture: texture,
                                          cursor: point, accent: .controlAccentColor)
                WindowEffectEngine.shared.play(job)
                // 隐藏与动画并行：覆盖层首帧已画出窗口原貌，hide 后由动画接管视觉。
                action()
            }
        }
    }

    /// 截屏 → 启动 Vacuum 覆盖层 → 放行原事件。用于要让系统真正处理的关闭/最小化/全屏。
    private func playBeforeNative(windowID: CGWindowID, point: CGPoint, completion: (() -> Void)? = nil) {
        let frame = frameForWindow(windowID) ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { completion?(); return }
            let image = await WindowEffectEngine.shared.capture(windowID: windowID)
            let texture = image.flatMap { WindowEffectEngine.shared.texture(from: $0) }
            await MainActor.run {
                let job = WindowEffectJob(effect: .vacuum, frame: frame, texture: texture,
                                          cursor: point, accent: .controlAccentColor)
                WindowEffectEngine.shared.play(job)
                completion?()
            }
        }
    }

    /// 应用从隐藏恢复：截屏主窗口 → 播放 Glint 流光。
    private func playGlint(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard WindowEffectEngine.shared.isReady else { return }
        guard let windowID = frontWindowID(pid: pid), let frame = frameForWindow(windowID) else { return }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        Task.detached(priority: .userInitiated) {
            let image = await WindowEffectEngine.shared.capture(windowID: windowID)
            let texture = image.flatMap { WindowEffectEngine.shared.texture(from: $0) }
            await MainActor.run {
                let job = WindowEffectJob(effect: .glint, frame: frame, texture: texture,
                                          cursor: point, accent: .controlAccentColor)
                WindowEffectEngine.shared.play(job)
            }
        }
        log("恢复显示 pid=\(pid) → Glint")
    }

    // MARK: - 事件 hold / repost

    private func hold(_ event: CGEvent, timeout: Double = 0.3, work: (@escaping () -> Void) -> Void) {
        guard let copy = event.copy() else { return }
        stateLock.lock()
        holding = true
        heldEvents = [copy]
        holdStarted = CFAbsoluteTimeGetCurrent()
        generation += 1
        let gen = generation
        stateLock.unlock()
        let release: () -> Void = { [weak self] in self?.release(generation: gen) }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + timeout, execute: release)
        work(release)
    }

    private func release(generation gen: Int) {
        stateLock.lock()
        guard holding, generation == gen else { stateLock.unlock(); return }
        let events = heldEvents
        heldEvents = []
        holding = false
        stateLock.unlock()
        repost(events)
    }

    private func releaseAll() {
        stateLock.lock()
        let events = heldEvents
        heldEvents = []
        holding = false
        generation += 1
        stateLock.unlock()
        repost(events)
    }

    private func repost(_ events: [CGEvent]) {
        for e in events {
            e.setIntegerValueField(.eventSourceUserData, value: Self.repostTag)
            e.post(tap: .cghidEventTap)
        }
    }

    // MARK: - 窗口查询工具

    /// 屏幕点下的顶层窗口：返回 pid、windowID 与命中元素。
    private func windowOwner(at point: CGPoint) -> (pid_t, CGWindowID, AXUIElement?)? {
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in infos {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t else { continue }
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: Any],
                  let x = b["X"] as? CGFloat, let y = b["Y"] as? CGFloat,
                  let w = b["Width"] as? CGFloat, let h = b["Height"] as? CGFloat else { continue }
            let frame = CGRect(x: x, y: y, width: w, height: h)
            guard frame.contains(point) else { continue }
            guard point.x - frame.minX < 80, point.y - frame.minY < 60 else { return nil }
            let appEl = AXUIElementCreateApplication(pid)
            var hit: AXUIElement?
            AXUIElementCopyElementAtPosition(appEl, Float(point.x), Float(point.y), &hit)
            return (pid, wid, hit)
        }
        return nil
    }

    private enum Button { case close, minimize, zoom }

    private func trafficButton(at point: CGPoint, hitElement: AXUIElement?, pid: pid_t) -> Button? {
        let appEl = AXUIElementCreateApplication(pid)
        if let hitElement, let subrole = axString(hitElement, kAXSubroleAttribute) {
            switch subrole {
            case "AXCloseButton": return .close
            case "AXMinimizeButton": return .minimize
            case "AXZoomButton": return .zoom
            default: break
            }
        }
        // 回退：直接读三个按钮的 frame。
        guard let windows = axArray(appEl, kAXWindowsAttribute) else { return nil }
        for win in windows {
            let candidates: [(String, Button)] = [
                ("AXCloseButton", .close),
                ("AXMiniaturizeButton", .minimize),
                ("AXZoomButton", .zoom)
            ]
            for (attr, button) in candidates {
                guard let btn = axElement(win, attr),
                      let p = axPointValue(btn, kAXPositionAttribute),
                      let sz = axSizeValue(btn, kAXSizeAttribute) else { continue }
                // 交通灯按钮实际点击热区比 frame 略大，留 5pt 容差提升命中率。
                if CGRect(origin: p, size: sz).insetBy(dx: -5, dy: -5).contains(point) { return button }
            }
        }
        return nil
    }

    private func frontWindowID(pid: pid_t) -> CGWindowID? {
        let appEl = AXUIElementCreateApplication(pid)
        guard let windows = axArray(appEl, kAXWindowsAttribute),
              let first = windows.first else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(first, "AXWindowNumber" as CFString, &ref) == .success else { return nil }
        if let num = ref as? Int { return CGWindowID(num) }
        if let num = ref as? NSNumber { return CGWindowID(num.intValue) }
        return nil
    }

    private func frameForWindow(_ windowID: CGWindowID) -> CGRect? {
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in infos {
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID, wid == windowID,
                  let b = info[kCGWindowBounds as String] as? [String: Any],
                  let x = b["X"] as? CGFloat, let y = b["Y"] as? CGFloat,
                  let w = b["Width"] as? CGFloat, let h = b["Height"] as? CGFloat else { continue }
            return CGRect(x: x, y: y, width: w, height: h)
        }
        return nil
    }

    // MARK: - AX 工具

    private func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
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

    func log(_ message: String) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(df.string(from: Date())) \(message)\n"
        let dir = NSHomeDirectory() + "/Library/Logs/EdgeDock"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/window-effect.log"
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

private let animationEventCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<WindowAnimationController>.fromOpaque(refcon).takeUnretainedValue()
    return controller.handle(event: event, type: type)
}
