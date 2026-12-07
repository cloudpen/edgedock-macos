import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var windowController: DockWindowController!
    private var preferences: PreferencesWindowController!
    private var trustPollTimer: Timer?
    private var wasTrusted = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 先把旧版本存下的绝对长度、旧厚度语义折算好，再建窗口，避免面板先按旧值闪一下。
        Settings.shared.adoptLegacyPanelLengthRatioIfNeeded()
        Settings.shared.adoptLegacyDockThicknessIfNeeded()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = makeStatusBarIcon()
        statusItem.button?.toolTip = "EdgeDock · 边缘 Dock"
        statusItem.menu = statusMenu

        windowController = DockWindowController()
        windowController.show()

        WindowAvoidance.shared.start { [weak self] in
            self?.windowController.panelScreenFrame
        }

        preferences = PreferencesWindowController()

        // 启动系统「正在播放」实时监听：切歌事件驱动，供播放浮层第一时间
        // 更新曲名与封面（取代滞后的 session.json 文件轮询）。
        NowPlayingWatcher.shared.start()

        // 上一个实例若开启过「隐藏系统 Dock」，这里对齐一次（强杀未还原时兜底）。
        // 接管 Cmd+Tab 且选择了联动时，同样压住原生 Dock，避免两套界面叠加。
        SystemDockController.shared.sync(enabled: Self.shouldHideSystemDock)

        // 设置里开启过接管时，启动即装事件点击；默认关闭则完全不触碰系统快捷键。
        if Settings.shared.useAppSwitcher && !AXIsProcessTrusted() {
            // 已确认接受接管但尚未授权：启动即弹一次系统授权请求。
            PreferencesStore.requestAccessibility()
        }
        AppSwitcherController.shared.sync(enabled: Settings.shared.useAppSwitcher)

        // 标题栏动画与「最小化改为隐藏」共用同一个鼠标 tap，二者互斥：
        // 动画开启时由 WindowAnimationController 统一接管三色按钮；否则回退到原控制器。
        WindowAnimationController.syncHandlers()

        // EdgeDock 是 accessory 应用，用户去系统设置授权后不会触发本应用激活通知，
        // 因此用定时器轮询授权状态：一旦从未授权变为已授权，立即安装事件点击。
        wasTrusted = AXIsProcessTrusted()
        trustPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.pollTrust()
        }
    }

    private func pollTrust() {
        let trusted = AXIsProcessTrusted()
        guard trusted != wasTrusted else { return }
        wasTrusted = trusted
        if Settings.shared.useAppSwitcher {
            AppSwitcherController.shared.sync(enabled: trusted)
        }
        WindowAnimationController.syncHandlers()
        if trusted { syncDock() }
    }

    private func syncDock() {
        SystemDockController.shared.sync(enabled: Self.shouldHideSystemDock)
    }

    func applicationWillTerminate(_ notification: Notification) {
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        // 退出后没人再管原生 Dock，按备份还原，避免把用户的 Dock 永久藏起来。
        SystemDockController.shared.sync(enabled: false)
        // 事件点击随进程退出自动失效，这里显式卸载一次，确保原生切换器立刻恢复。
        AppSwitcherController.shared.sync(enabled: false)
        MinimizeToHideController.shared.sync(enabled: false)
        WindowAnimationController.shared.sync(enabled: false)
    }

    private static var shouldHideSystemDock: Bool {
        Settings.shared.hideSystemDock
    }

    // MARK: - Status menu

    private lazy var statusMenu: NSMenu = {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(openPreferences),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let aboutItem = NSMenuItem(
            title: "关于 EdgeDock",
            action: #selector(showAbout),
            keyEquivalent: ""
        )
        aboutItem.target = self
        menu.addItem(aboutItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 EdgeDock",
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }()

    @objc private func openPreferences() {
        preferences.toggle()
    }

    @objc private func showAbout() {
        AboutWindowController.shared.toggle()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Icon

    private func makeStatusBarIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18))
        image.lockFocus()

        let outline = NSBezierPath(
            roundedRect: NSRect(x: 1.5, y: 1.5, width: 15, height: 15),
            xRadius: 3.5,
            yRadius: 3.5
        )
        NSColor.black.setStroke()
        outline.lineWidth = 1.4
        outline.stroke()

        for index in 0..<3 {
            let dot = NSBezierPath(
                ovalIn: NSRect(x: 4.2 + CGFloat(index) * 4.5, y: 7.5, width: 2.6, height: 2.6)
            )
            NSColor.black.setFill()
            dot.fill()
        }

        image.unlockFocus()
        image.isTemplate = true
        return image
    }
}
