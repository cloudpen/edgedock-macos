import AppKit

final class DockWindowController: NSWindowController {

    private let effectView: NSVisualEffectView
    private let dockView: DockView
    private var globalMonitor: Any?
    private var hideTimer: Timer?
    private var trashRefreshTimer: Timer?
    private var coverageTimer: Timer?
    private var badgeTimer: Timer?
    /// 后台正在读角标，避免请求堆积。
    private var badgeReading = false
    private var trashIsFull = false
    private var isVisible = false
    /// 有普通窗口压在 Dock 上时置真：此时即使没开「自动隐藏」也要让位。
    private var isCovered = false
    /// 有应用窗口处于接近全屏状态时置真：此时 Dock 彻底隐藏，鼠标靠近边缘也不滑出。
    private var isFullscreenActive = false
    /// 全屏让位时窗口被完全收起（orderOut）而非滑到屏外：
    /// 滑出仍会在屏幕边缘残留一条线与阴影，全屏场景下必须彻底不可见。
    private var isOrderedOutForFullscreen = false
    /// 鼠标移动时复核全屏状态的节流时间戳。
    private var lastCoverageProbe = Date.distantPast
    /// 全屏状态首次出现偏离的时间戳（用于去抖）。
    private var fullscreenSince: Date?
    /// 上次记录到探针日志里的全屏状态（只在变化时记一行）。
    private var lastLoggedFullscreen = false

    private let triggerThickness: CGFloat = 12

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 76),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.acceptsMouseMovedEvents = true

        let effect = NSVisualEffectView(frame: window.contentView!.bounds)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 18
        effect.layer?.masksToBounds = true

        // 容器只负责承载：模糊背景与图标分层放置，
        // 这样降低背景透明度时图标本身不会被一起淡化。
        let container = NSView(frame: window.contentView!.bounds)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        // 背景尺寸随形态变化（Dock 形态只占贴屏的一条），不跟着窗口自动拉伸
        container.addSubview(effect)
        window.contentView = container

        let view = DockView(frame: effect.bounds)
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)

        self.effectView = effect
        self.dockView = view
        super.init(window: window)

        view.onMouseActivity = { [weak self] in self?.show() }
        view.onMouseLeave = { [weak self] in self?.scheduleHide() }
        view.onGeometryChange = { [weak self] in self?.reposition(animated: false) }
        view.onPreferredLengthChange = { [weak self] length in self?.applyDockLength(length) }
        view.onDownloadsClick = { [weak self] anchor in
            guard let self = self, let folder = self.downloadsFolderURL() else { return }
            LauncherPanelController.shared.hide()
            DownloadsStackController.shared.toggle(anchor: anchor, edge: Settings.shared.edge, folder: folder)
        }
        view.onLauncherClick = { anchor in
            DownloadsStackController.shared.hide()
            LauncherPanelController.shared.toggle(anchor: anchor, edge: Settings.shared.edge)
        }
        view.onOtherItemClick = {
            DownloadsStackController.shared.hide()
            LauncherPanelController.shared.hide()
        }
        view.onFilesTrashed = { [weak self] in
            // 删除是异步的，稍等系统移动完成再刷新废纸篓图标
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let self = self else { return }
                AppCollector.shared.trashKnownFullCache = true
                self.setTrashIcon(full: true)
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsDidChange),
            name: Settings.didChange,
            object: nil
        )
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(applicationsDidChange),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(applicationsDidChange),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )

        startMouseMonitoring()
        trashIsFull = AppCollector.shared.trashState() ?? AppCollector.shared.trashKnownFullCache
        reload()
        applyBackgroundAppearance()
        isVisible = false
        reposition(animated: false)
        window.orderFront(nil)

        // 定期检查废纸篓满/空状态，变化时才刷新（避免影响放大动画）
        trashRefreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshTrashIfNeeded()
        }

        // Dock 形态：被普通窗口压住时主动让位，鼠标回到边缘再滑出来
        coverageTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.refreshCoverage()
        }

        // 消息数量角标：读系统 Dock 的角标数字，每两秒同步一次
        badgeTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshBadges()
        }
        refreshBadges()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let monitor = globalMonitor { NSEvent.removeMonitor(monitor) }
        hideTimer?.invalidate()
        trashRefreshTimer?.invalidate()
        coverageTimer?.invalidate()
        badgeTimer?.invalidate()
    }

    // MARK: - Data

    func reload() {
        dockView.items = AppCollector.shared.collect()
        reposition(animated: false)
        refreshBadges()
    }

    /// 同步各应用的角标数字。读辅助功能要跨进程，放到后台队列，别拖住动画。
    private func refreshBadges() {
        guard Settings.shared.showBadges else {
            badgeReading = false
            dockView.applyBadges([:])
            return
        }
        guard !badgeReading else { return }
        badgeReading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let texts = BadgeReader.shared.read()
            DispatchQueue.main.async {
                self?.badgeReading = false
                // nil = 这次没读到（Dock 重启/无响应），保留上次角标，避免闪没
                if let texts { self?.dockView.applyBadges(texts) }
            }
        }
    }

    private func refreshTrashIfNeeded() {
        // 读不到（无完全磁盘访问权限）时保持现有状态，避免图标来回跳
        guard let full = AppCollector.shared.trashState() else { return }
        AppCollector.shared.trashKnownFullCache = full
        guard full != trashIsFull else { return }
        setTrashIcon(full: full)
    }

    /// 只更新废纸篓那一项的图标，避免重建整个列表打断放大动画。
    private func setTrashIcon(full: Bool) {
        trashIsFull = full
        guard let index = dockView.items.firstIndex(where: { $0.kind == .trash }) else { return }
        var item = dockView.items[index]
        item.icon = AppCollector.makeTrashIcon(full: full)
        dockView.items[index] = item
    }

    // MARK: - Mouse monitoring

    private func startMouseMonitoring() {
        // 加入 leftMouseDragged：拖动文件靠近屏幕边缘时也能滑出 Dock，便于拖进废纸篓
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            self?.handleGlobalMouseMove()
        }
    }

    private func handleGlobalMouseMove() {
        // 拖动排序期间 Dock 必须留在原位，否则图标会跟着窗口跑
        if dockView.isReordering {
            show()
            return
        }
        let point = NSEvent.mouseLocation
        // 全屏/覆盖状态复核（0.2s 节流）：进入全屏时借此尽快让位，
        // 退出全屏时借此尽快恢复，都不必等 0.8s 的轮询周期。
        //
        // 注意这里**不能提前 return**：复核只是把状态刷新到最新，
        // 之后的贴边唤出判定必须照常执行。早期版本在「非全屏且无覆盖」
        // 时直接返回，等于把贴边唤出整段跳过——表现为常态下鼠标贴边
        // 也唤不出 EdgeDock。
        if Date().timeIntervalSince(lastCoverageProbe) > 0.2 {
            lastCoverageProbe = Date()
            refreshCoverage()
        }
        // 原生全屏期间彻底让位：鼠标靠近边缘也不再滑出 Dock。
        if isFullscreenActive {
            // 直接收起，不排定时器：全屏期间鼠标一直在动，排定时器只会在
            // 退出全屏后的恢复瞬间把它抢着收回去。
            if isVisible {
                hideNow(fullscreen: true)
            }
        } else if window?.frame.contains(point) == true
            || isNearEdge(point)
            || DownloadsStackController.shared.contains(point)
            || LauncherPanelController.shared.contains(point)
            || MediaControlsController.shared.contains(point) {
            show()
        } else {
            scheduleHide()
        }
        // 悬停判定同步做一次：Dock 是浮动窗口，常不是前台应用，
        // 只靠视图自身的鼠标事件会漏掉。
        dockView.refreshHoverFromGlobalMouse()
    }

    private func downloadsFolderURL() -> URL? {
        guard let item = dockView.items.first(where: { $0.kind == .downloads }) else { return nil }
        return item.bundleURL
    }

    private func isNearEdge(_ point: NSPoint) -> Bool {
        // 只认固定主屏（screens[0]）边缘：鼠标在副屏贴边不应把 Dock 唤出来。
        // 不能用 NSScreen.main——用户在副屏点窗口后它会漂移成副屏。
        guard let screen = NSScreen.screens.first else { return false }
        let frame = screen.frame
        switch Settings.shared.edge {
        case .left:
            return point.x >= frame.minX && point.x <= frame.minX + triggerThickness
        case .right:
            return point.x <= frame.maxX && point.x >= frame.maxX - triggerThickness
        case .bottom:
            return point.y >= frame.minY && point.y <= frame.minY + triggerThickness
        }
    }

    // MARK: - Visibility

    func show() {
        // 恢复显示时一并作废可能遗留的收起定时器：全屏期间鼠标移动会排下
        // 0.45s 的收起任务，若不清掉，它会在恢复后把刚出现的 Dock 又收回去，
        // 表现为「退出全屏后闪一下又消失」。
        hideTimer?.invalidate()
        hideTimer = nil
        // 兜底归位：窗口若因旧版 NSScreen.main 漂移被定到副屏，即使 isVisible
        // 仍为真，也必须重新定位回主屏，否则会永久留在副屏。
        let offPrimary = isWindowOffPrimaryScreen()
        let needsDisplay = !isVisible || isOrderedOutForFullscreen || offPrimary
        isVisible = true
        isOrderedOutForFullscreen = false
        guard needsDisplay else { return }
        window?.orderFront(nil)
        // 收起时为消除边缘细线关掉了阴影，恢复显示时按背景不透明度还原。
        applyBackgroundAppearance()
        reposition(animated: offPrimary ? false : true)
    }

    /// 窗口是否偏离固定主屏（screens[0]）。用于纠正历史上被定到副屏的窗口。
    private func isWindowOffPrimaryScreen() -> Bool {
        guard let window, let primary = NSScreen.screens.first else { return false }
        let f = window.frame
        let p = primary.frame
        // 收起时窗口本就在屏外，这里只关心「可见状态下是否离开了主屏」。
        return f.minX < p.minX - 1 || f.maxX > p.maxX + 1
            || f.minY < p.minY - 1 || f.maxY > p.maxY + 1
    }

    /// 让位收起：**任何情况下都彻底 `orderOut`**。
    ///
    /// 早期版本在「普通覆盖让位」时走滑出动画、留 3pt 边缘供贴边感应；
    /// 但窗口阴影会连同这 3pt 一起在全屏内容左侧画出一条贯穿上下的细线。
    /// 边缘感应由全局鼠标监听提供，不依赖窗口留在屏上，因此不存在保留那 3pt 的必要。
    private func hideNow(fullscreen: Bool) {
        hideTimer?.invalidate()
        hideTimer = nil
        guard isVisible else { return }
        isVisible = false
        // 附属浮层一并收起：tooltip、下载堆栈、媒体控制、窗口预览都可能在
        // 主窗口收起后仍留在屏幕上，形成半截残影。
        dismissTransientPanels()
        guard let window else { return }
        // 双保险：先把窗口推到完全屏外（不留 hiddenRemain），关掉阴影，再 orderOut。
        let screen = targetScreen()
        let size = dockView.preferredWindowSize(for: screen)
        window.setFrame(frame(forVisible: false, size: size, screen: screen), display: false)
        window.hasShadow = false
        window.orderOut(nil)
        isOrderedOutForFullscreen = true
        _ = fullscreen
    }

    /// 收起所有可能独立于主窗口显示的浮层。
    private func dismissTransientPanels() {
        dockView.hideTooltip()
        DownloadsStackController.shared.hide()
        LauncherPanelController.shared.hide()
        MediaControlsController.shared.hide()
        WindowPreviewController.shared.hide()
    }

    private func scheduleHide() {
        // 被窗口压住时按「临时让位」处理：即使没开自动隐藏，鼠标离开也要收起
        guard Settings.shared.autoHide || isCovered, !dockView.isReordering else { return }
        // 弹出面板打开时 Dock 保持常驻，避免面板悬空
        guard DownloadsStackController.shared.panelFrame == nil,
              LauncherPanelController.shared.panelFrame == nil else { return }
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            guard let self = self, self.isVisible, !self.dockView.isReordering else { return }
            if self.isFullscreenActive {
                self.hideNow(fullscreen: true)
                return
            }
            // 定时器排下之后条件可能已经变了（例如这一瞬间退出全屏、Dock 刚恢复），
            // 必须重新校验，否则会把刚显示出来的 Dock 又收回去。
            guard Settings.shared.autoHide || self.isCovered else { return }
            let point = NSEvent.mouseLocation
            if self.window?.frame.contains(point) == true
                || self.isNearEdge(point)
                || DownloadsStackController.shared.contains(point)
                || LauncherPanelController.shared.contains(point)
                || MediaControlsController.shared.contains(point) { return }
            self.hideNow(fullscreen: false)
        }
    }

    // MARK: - Geometry

    /// Dock 形态下背景只占贴着屏幕的那一条；窗口另一侧多出来的透明区留给放大的图标。
    private func layoutBackground() {
        guard let window, let content = window.contentView else { return }
        let bounds = content.bounds

        var frame = bounds
        if Settings.shared.mode == .dock {
            let thickness = CGFloat(Settings.shared.dockThickness)
            switch Settings.shared.edge {
            case .left:
                frame = CGRect(x: 0, y: 0, width: thickness, height: bounds.height)
            case .right:
                frame = CGRect(x: bounds.width - thickness, y: 0, width: thickness, height: bounds.height)
            case .bottom:
                frame = CGRect(x: 0, y: 0, width: bounds.width, height: thickness)
            }
        }
        effectView.frame = frame
        effectView.layer?.cornerRadius = Settings.shared.mode == .dock ? 18 : 12
    }

    /// EdgeDock 固定贴主屏。
    ///
    /// 关键：不能再用 `NSScreen.main`——它不是「带菜单栏的主屏」，而是
    /// 「当前拥有键盘焦点窗口的屏幕」。用户在副屏点一下应用，main 就变成副屏，
    /// 随后任意一次 reposition/applyDockLength/hideNow 都会把窗口 setFrame 到副屏。
    /// 真正的固定主屏永远是 `NSScreen.screens[0]`（数组首项即带菜单栏那块）。
    private func targetScreen() -> NSScreen {
        NSScreen.screens[0]
    }

    private func frame(forVisible visible: Bool, size: NSSize, screen: NSScreen) -> NSRect {
        let s = screen.frame
        // 收起时一律推到完全屏外：现在所有让位都走 orderOut，不再需要留
        // 3pt 边缘供感应；留着反而会让阴影在屏幕边缘画出一条细线。
        let remain: CGFloat = 0
        switch Settings.shared.edge {
        case .left:
            let x = visible ? s.minX : s.minX - size.width + remain
            return NSRect(x: x, y: s.midY - size.height / 2, width: size.width, height: size.height)
        case .right:
            let x = visible ? s.maxX - size.width : s.maxX - remain
            return NSRect(x: x, y: s.midY - size.height / 2, width: size.width, height: size.height)
        case .bottom:
            let y = visible ? s.minY : s.minY - size.height + remain
            return NSRect(x: s.midX - size.width / 2, y: y, width: size.width, height: size.height)
        }
    }

    /// 背景不透明度：模糊层整体淡化，图标层不受影响。
    /// 数值取 0~1，1 为原始毛玻璃，0 为完全透明（只剩图标）。
    private func applyBackgroundAppearance() {
        let opacity = CGFloat(Settings.shared.backgroundOpacity)
        effectView.alphaValue = opacity
        effectView.isHidden = opacity <= 0.01
        window?.hasShadow = opacity > 0.03
    }

    func reposition(animated: Bool) {
        guard let window = window else { return }
        let screen = targetScreen()
        let size = dockView.preferredWindowSize(for: screen)

        window.setContentSize(size)
        layoutBackground()

        let target = frame(forVisible: isVisible, size: size, screen: screen)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(target, display: true)
            }
        } else {
            window.setFrame(target, display: true)
        }
    }

    /// 放大/还原时同步窗口长度：静态贴合图标，放大时临时伸展，避免边缘图标被裁切。
    private func applyDockLength(_ length: CGFloat) {
        guard let window = window, Settings.shared.mode == .dock, !dockView.isResizing else { return }
        let horizontal = Settings.shared.edge == .bottom
        // 厚度方向取「背景 + 放大溢出区」，不能直接用背景厚度，否则放大时图标被裁
        let cross = dockView.dockWindowCross
        let size = horizontal
            ? NSSize(width: length, height: cross)
            : NSSize(width: cross, height: length)
        let target = frame(forVisible: isVisible, size: size, screen: targetScreen())
        guard abs(target.width - window.frame.width) > 0.5 ||
              abs(target.height - window.frame.height) > 0.5 else { return }
        window.setFrame(target, display: true)
        layoutBackground()
        dockView.syncMouseLocation()
    }

    /// 供窗口避让模块读取面板占用的屏幕矩形。
    ///
    /// 必须返回「可见状态下应处的屏内矩形」，不能用 window.frame：
    /// 面板让位收起时 hideNow 会把窗口 setFrame 推到屏外再 orderOut，
    /// 若把屏外坐标交给避让模块，它会判定「窗口与面板无交集」而停止避让；
    /// 窗口继续盖在面板位置，coverage 又持续判定被覆盖，面板再也回不来——
    /// 表现为多次最大化后面板永久消失。
    var panelScreenFrame: NSRect? {
        guard let window else { return nil }
        return frame(forVisible: true, size: window.frame.size, screen: targetScreen())
    }

    // MARK: - Coverage

    /// 默认常显；一旦有别的应用窗口压在 Dock 条上，或某窗口几乎铺满整屏
    /// （应用内全屏，如 Skim/PDF 阅读器），就让位收起，避免盖住窗口内容。
    /// Dock 与面板两种形态都适用；鼠标再靠近屏幕边缘时照常滑出。
    private func refreshCoverage() {
        let fullscreen = detectFullscreenWindow()
        // 全屏状态单独记录：它比普通覆盖更严格，鼠标边缘也不再滑出。
        //
        // 去抖：窗口几何在动画过程中会逐帧变化，逐帧判定会让全屏状态
        // 在 true/false 之间反复跳变——每次跳变都会触发一轮原生 Dock 的
        // 拦截开关，等于把系统反复折腾。连续命中同一状态超过 0.25s
        // 才认可状态变化。
        if fullscreen == isFullscreenActive {
            fullscreenSince = nil
        } else {
            let since = fullscreenSince ?? Date()
            fullscreenSince = since
            guard Date().timeIntervalSince(since) >= 0.25 else {
                // 还在观察期：沿用旧状态，不做切换。
                return
            }
        }
        isFullscreenActive = fullscreen
        if fullscreen != lastLoggedFullscreen {
            lastLoggedFullscreen = fullscreen
            SystemDockController.shared.logEvent("全屏状态变更 -> \(fullscreen)")
        }
        // 全屏期间让原生 Dock 的边缘唤出失效：偏好键压不住侧边热区
        // （实测贴边仍秒出），改在事件层拦截，不再冻结 Dock 进程。
        SystemDockController.shared.setFullscreenFrozen(fullscreen)

        // covered 必须用去抖后的 isFullscreenActive。早期版本用未去抖的
        // fullscreen，全屏状态抖动时会绕过上面的去抖直接驱动 hide/show，
        // 表现为全屏切换时 EdgeDock 反复闪现。
        let covered = detectCoverage() || isFullscreenActive
        guard covered != isCovered else { return }
        let wasCovered = isCovered
        isCovered = covered
        if covered {
            guard isVisible else { return }
            // 全屏时即使鼠标恰好停在 Dock 上也要让位；普通覆盖才尊重悬停操作。
            if !isFullscreenActive, window?.frame.contains(NSEvent.mouseLocation) == true { return }
            hideNow(fullscreen: isFullscreenActive)
        } else if wasCovered {
            // 全屏/覆盖解除：立即恢复常显，并清掉全屏期间遗留的收起定时器。
            show()
        }
    }

    /// Dock 背景条在屏幕上「应该」占的矩形（不含放大溢出区）。
    /// 收起时窗口被推到屏幕外，这里按可见位置还原，保证覆盖状态判断稳定。
    private func backgroundFrameOnScreen() -> CGRect? {
        guard let window else { return nil }
        let frame = window.frame
        // 面板形态用实际窗口厚度；Dock 形态用设定的背景条厚度（放大溢出区不算）。
        let thickness: CGFloat = Settings.shared.mode == .dock
            ? CGFloat(Settings.shared.dockThickness)
            : frame.width  // 左/右贴边时宽度即厚度；bottom 分支另算
        // 固定取主屏：窗口若曾漂到副屏，window.screen 就不可信了。
        let screen = NSScreen.screens[0].frame
        switch Settings.shared.edge {
        case .left:
            return CGRect(x: screen.minX, y: frame.minY,
                          width: Settings.shared.mode == .dock ? thickness : frame.width,
                          height: frame.height)
        case .right:
            let w = Settings.shared.mode == .dock ? thickness : frame.width
            return CGRect(x: screen.maxX - w, y: frame.minY, width: w, height: frame.height)
        case .bottom:
            let h = Settings.shared.mode == .dock ? thickness : frame.height
            return CGRect(x: frame.minX, y: screen.minY, width: frame.width, height: h)
        }
    }

    /// 该窗口是否属于「会被避让模块收进内沿的普通最大化窗口」。
    /// 判据与 WindowAvoidance.isMaximized 保持一致：贴合 visibleFrame 且不等于整屏。
    /// 这类窗口交给避让模块处理，coverage 不再把它算作覆盖，避免与避让打架。
    private func isAvoidableMaximized(_ frame: CGRect) -> Bool {
        guard Settings.shared.mode == .panel, Settings.shared.avoidMaximized else { return false }
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(
            NSPoint(x: frame.midX, y: frame.midY), $0.frame, false
        ) }) else { return false }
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

    /// 判断是否有普通窗口实质压住 Dock 条（重叠面积超过四成）。
    private func detectCoverage() -> Bool {
        guard let dockRect = backgroundFrameOnScreen(),
              dockRect.width > 0, dockRect.height > 0 else { return false }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        // CGWindowList 用主屏左上为原点，统一换算回 AppKit 的左下坐标
        let flipBase = NSScreen.screens[0].frame.height
        let myPID = Int(ProcessInfo.processInfo.processIdentifier)
        let dockArea = dockRect.width * dockRect.height

        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int, pid != myPID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0.3,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat,
                  let yTop = bounds["Y"] as? CGFloat,
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat,
                  width > 80, height > 80 else { continue }

            let frame = CGRect(x: x, y: flipBase - yTop - height, width: width, height: height)
            // 面板形态 + 开启避让时，普通最大化窗口由 WindowAvoidance 收进内沿，
            // 面板应保持常显。若这里先把它算作覆盖而 hide 面板，会与避让模块
            // 形成死锁：面板 hide → 避让拿不到屏内矩形 → 窗口继续覆盖 → 面板不恢复。
            if isAvoidableMaximized(frame) { continue }
            let overlap = frame.intersection(dockRect)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            if overlap.width * overlap.height / dockArea > 0.4 { return true }
        }
        return false
    }

    /// **固定主屏**上是否有应用窗口处于真正的全屏状态。
    ///
    /// 只看主屏（`NSScreen.screens[0]`），不用 `NSScreen.main`（会随焦点漂移），
    /// 也不遍历外接屏：扩展屏上的全屏窗口不应影响主屏 EdgeDock 的显示。
    ///
    /// 难处：Skim 这类「应用内全屏」窗口是 `(0,33,1470,923)`，与「普通最大化」
    /// `(0,33,1470,923)` 在窗口列表里几何完全相同——用「是否盖住菜单栏」分不开。
    /// 实测可用的区分点有三个，任一命中即认定主屏全屏：
    /// 1. 窗口占满**整屏**（顶边抵达屏幕顶端，盖住菜单栏）→ 原生全屏 Space；
    /// 2. 窗口铺满可见区、横向从 x=0 铺到整屏宽，且**主屏上只剩这一个 layer0 可见窗口**
    ///    → 全屏时系统会把它独占一个 Space，其它应用窗口全部 `onScreen=false`；
    ///    而普通最大化时桌面上还有其它窗口可见（计数 ≥ 2）。
    /// 3. 窗口贴齐 visibleFrame 且该进程的 `AXFullScreen` 为 true（网页视频全屏）。
    ///
    /// 三条都不把「日常最大化」算作全屏，否则 EdgeDock 会被常态收起。
    private func detectFullscreenWindow() -> Bool {
        guard let primary = NSScreen.screens.first else { return false }
        let full = primary.frame
        let visible = primary.visibleFrame
        let fullArea = full.width * full.height
        guard fullArea > 0 else { return false }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        // CGWindowList 用主屏左上角为原点、y 向下；NSScreen.frame 用主屏左下角为原点、y 向上。
        // 两个坐标系共用主屏原点，翻转基准取主屏高度即可，对主屏与外接屏都成立。
        let flipBase = full.height
        let myPID = Int(ProcessInfo.processInfo.processIdentifier)

        // 一次性收集所有可见的 layer0 应用窗口，换算到 AppKit 全局坐标。
        // 同时保留 pid：网页视频全屏需要向该进程问 AXFullScreen 才能与普通最大化区分。
        var windows: [(pid: Int32, frame: CGRect)] = []
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int, pid != myPID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0.3,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat,
                  let yTop = bounds["Y"] as? CGFloat,
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat,
                  width > 100, height > 100 else { continue }
            windows.append((Int32(pid), CGRect(x: x, y: flipBase - yTop - height, width: width, height: height)))
        }
        guard !windows.isEmpty else { return false }

        // 只统计中心点落在主屏范围内的窗口，扩展屏窗口一律不参与判定。
        let onScreen = windows.filter {
            NSMouseInRect(NSPoint(x: $0.frame.midX, y: $0.frame.midY), full, false)
        }
        guard !onScreen.isEmpty else { return false }

        // 判据三：系统全屏（含网页视频的 HTML5 元素全屏）。
        // 这类窗口贴齐 visibleFrame、顶边停在菜单栏下沿，既不盖住菜单栏（判据一失败），
        // 屏幕上也常有其它窗口（判据二的 count==1 失败）。唯一可靠的信号是问系统
        // 该窗口自身是不是全屏：AXFullScreen 为 true。普通最大化返回 false，不会误判。
        for entry in onScreen {
            guard AXFullScreenProbe.isFullScreen(pid: entry.pid) else { continue }
            let frame = entry.frame
            if frame.height >= visible.height * 0.95,
               frame.width >= full.width * 0.95,
               frame.minX <= full.minX + 6 {
                return true
            }
        }

        // 固定主屏判定，结果不依赖 EdgeDock 窗口当前所在屏幕：
        // 全屏让位时窗口 orderOut，其 screen 会随鼠标在「主屏 / 外接屏」之间漂移，
        // 若以它为准会让检测结果反复跳变、触发 show/hide 循环。
        for entry in onScreen {
            let frame = entry.frame
            // 判据一：原生全屏 Space —— 顶边抵屏幕顶端（盖住菜单栏）且横向铺满整屏。
            if frame.maxY >= full.maxY - 3,
               frame.minX <= full.minX + 3, frame.maxX >= full.maxX - 3,
               (frame.width * frame.height) / fullArea >= 0.95 {
                return true
            }
            // 判据二：应用内全屏，铺满可见区、贴齐屏幕左右端，且主屏只剩这一个窗口。
            // 普通最大化已由 WindowAvoidance 内缩为 x=56/w=1414，不会命中。
            if frame.height >= visible.height * 0.95,
               frame.width >= full.width * 0.98,
               frame.minX <= full.minX + 3,
               onScreen.count == 1 {
                return true
            }
        }
        return false
    }

    // MARK: - Notifications

    @objc private func settingsDidChange() {
        applyBackgroundAppearance()
        DownloadsStackController.shared.hide()
        guard !dockView.isResizing, !dockView.isReordering else { return }
        reload()
        isVisible = true
        reposition(animated: true)
    }

    @objc private func applicationsDidChange() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.reload()
        }
    }
}
