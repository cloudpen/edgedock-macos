import AppKit
import ApplicationServices

/// 接管系统级 Cmd+Tab / Cmd+` 的应用切换器。
///
/// 与「压制原生 Dock 热区」不同，这里走的是键盘事件路径：
/// CGEventTap 在 HID 层拦下按键，吞掉原生事件后由自建浮层完成切换。
/// 事件层与 Space 无关，浮层设了 .fullScreenAuxiliary，因此全屏下同样可用。
///
/// 安全兜底：事件点击被系统反复禁用时自动卸载，恢复原生切换器；
/// 权限未授权或开关关闭时不安装点击，绝不影响系统原有行为。
final class AppSwitcherController {

    static let shared = AppSwitcherController()

    private let panel = SwitcherPanel()
    private let mruKey = "EdgeDock.switcherMRU"

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var installed = false
    private var disabledCount = 0

    private var visible = false
    private var apps: [NSRunningApplication] = []
    private var selection = 0
    private var commandDown = false
    private var shiftDown = false

    /// bundleID 或应用包路径，最近使用的排在前面。
    private var mru: [String]

    private init() {
        mru = UserDefaults.standard.stringArray(forKey: mruKey) ?? []
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.remember(app)
        }
    }

    // MARK: - 安装 / 卸载

    /// 与设置开关对齐。默认不接管，用户开启后才安装事件点击。
    func sync(enabled: Bool) {
        log("sync enabled=\(enabled) trusted=\(AXIsProcessTrusted())")
        if enabled { install() } else { uninstall() }
    }

    var isActive: Bool { installed }

    private func install() {
        guard !installed else { return }
        // 没有辅助功能权限就装不上点击；此时保持原生切换器可用。
        guard AXIsProcessTrusted() else {
            log("辅助功能未授权，跳过安装")
            return
        }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { proxy, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<AppSwitcherController>.fromOpaque(userInfo).takeUnretainedValue()
            return controller.handle(proxy: proxy, type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) else {
            log("tapCreate 失败")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
        installed = true
        disabledCount = 0
        log("事件点击已安装")
    }

    /// 诊断日志：验证事件点击是否真的收到 Tab / ` 按键。
    private let logURL: URL? = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/EdgeDock", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("switcher.log")
    }()

    private func log(_ text: String) {
        guard let url = logURL,
              let data = ("\(Date()) \(text)\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            handle.write(data)
        } else {
            try? data.write(to: url)
        }
    }

    private func uninstall() {
        hide()
        guard installed else { return }
        log("事件点击已卸载")
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        eventTap = nil
        runLoopSource = nil
        installed = false
    }

    deinit {
        // 单例不会走到这里；保留兜底，避免将来改成多实例时残留点击。
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    // MARK: - 事件入口

    private func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // 系统可能因为回调超时禁用点击。重新启用几次；反复失败则卸载，
        // 把系统切换器还给用户，避免全局快捷键彻底失效。
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            disabledCount += 1
            if disabledCount <= 3, let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.uninstall()
                    Settings.shared.useAppSwitcher = false
                }
            }
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .flagsChanged:
            handleFlags(event)
            return Unmanaged.passUnretained(event)

        case .keyDown:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            let command = flags.contains(.maskCommand)
            let shift = flags.contains(.maskShift)

            // Tab：切换应用
            if keyCode == 48 && command {
                log("Tab keyDown 命中")
                DispatchQueue.main.async { [weak self] in
                    self?.moveSelection(backward: shift)
                }
                return nil
            }

            // `（反引号）：切换当前选中应用的窗口；面板未显示时切前台应用的窗口
            if keyCode == 10 && command {
                log("` keyDown 命中")
                DispatchQueue.main.async { [weak self] in
                    self?.cycleWindow(backward: shift)
                }
                return nil
            }

            // Esc：放弃本次切换，回到原应用
            if keyCode == 53 && visible {
                DispatchQueue.main.async { [weak self] in
                    self?.hide()
                }
                return nil
            }

            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleFlags(_ event: CGEvent) {
        let flags = event.flags
        let command = flags.contains(.maskCommand)
        let shift = flags.contains(.maskShift)

        if command {
            // Cmd 按下：只记状态，不预先收集应用，避免普通 Cmd 组合键弹面板。
            commandDown = true
            shiftDown = shift
        } else {
            // 松开 Cmd（或切换中 Cmd 已不在修饰键里）即确认。
            // 不以 commandDown 为门槛：tap 安装时 Cmd 可能已按住，
            // 若等不到「按下」这次 flagsChanged，面板会一直卡在屏幕上。
            commandDown = false
            shiftDown = false
            if visible {
                DispatchQueue.main.async { [weak self] in
                    self?.commit()
                }
            }
        }
    }

    // MARK: - 切换流程

    private func moveSelection(backward: Bool) {
        if !visible {
            begin(backward: backward)
            return
        }
        guard !apps.isEmpty else { return }
        let step = backward ? -1 : 1
        selection = (selection + step + apps.count) % apps.count
        refreshPanel()
    }

    private func begin(backward: Bool) {
        let front = NSWorkspace.shared.frontmostApplication
        apps = orderedApps()
        guard !apps.isEmpty else { return }

        // 从当前前台应用的下一个开始，与原生 Cmd+Tab 的习惯一致。
        let current = apps.firstIndex { sameApp($0, front) } ?? 0
        selection = backward
            ? (current - 1 + apps.count) % apps.count
            : (current + 1) % apps.count

        visible = true
        refreshPanel()
    }

    private func commit() {
        guard visible, apps.indices.contains(selection) else { hide(); return }
        let app = apps[selection]
        visible = false
        panel.hide()
        remember(app)
        app.activate(options: [.activateIgnoringOtherApps])
        apps = []
    }

    private func hide() {
        visible = false
        panel.hide()
        apps = []
    }

    private func refreshPanel() {
        guard apps.indices.contains(selection) else { return }
        let app = apps[selection]
        let windows = Self.windows(for: app)
        panel.show(
            apps: apps,
            selection: selection,
            windows: windows,
            windowSelection: windowSelection(for: app),
            onSelectApp: { [weak self] index in
                guard let self, self.apps.indices.contains(index) else { return }
                self.selection = index
                self.refreshPanel()
            },
            onSelectWindow: { [weak self] index in
                self?.raiseWindow(index, of: app)
            },
            onCommit: { [weak self] in
                self?.commit()
            },
            onCancel: { [weak self] in
                self?.hide()
            }
        )
    }

    // MARK: - 最近使用顺序

    private func remember(_ app: NSRunningApplication) {
        guard let key = Self.key(for: app) else { return }
        mru.removeAll { $0 == key }
        mru.insert(key, at: 0)
        if mru.count > 64 { mru = Array(mru.prefix(64)) }
        UserDefaults.standard.set(mru, forKey: mruKey)
    }

    private func orderedApps() -> [NSRunningApplication] {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && Self.key(for: $0) != nil
        }
        return running.sorted { lhs, rhs in
            let li = mru.firstIndex { $0 == Self.key(for: lhs) } ?? Int.max
            let ri = mru.firstIndex { $0 == Self.key(for: rhs) } ?? Int.max
            if li != ri { return li < ri }
            return (lhs.localizedName ?? "") < (rhs.localizedName ?? "")
        }
    }

    private static func key(for app: NSRunningApplication) -> String? {
        app.bundleIdentifier ?? app.bundleURL?.standardizedFileURL.path
    }

    private func sameApp(_ a: NSRunningApplication?, _ b: NSRunningApplication?) -> Bool {
        guard let a, let b else { return false }
        return Self.key(for: a) == Self.key(for: b)
    }

    // MARK: - 窗口切换（Cmd+`）

    /// 每个应用当前停在哪个窗口，按 pid 记录，下次接着往后切。
    private var windowCursor: [pid_t: Int] = [:]

    private func windowSelection(for app: NSRunningApplication) -> Int {
        windowCursor[app.processIdentifier] ?? 0
    }

    private func cycleWindow(backward: Bool) {
        let target: NSRunningApplication
        if visible, apps.indices.contains(selection) {
            target = apps[selection]
        } else if let front = NSWorkspace.shared.frontmostApplication {
            target = front
        } else {
            return
        }

        let windows = Self.windows(for: target)
        guard !windows.isEmpty else { return }
        let current = windowCursor[target.processIdentifier] ?? 0
        let next = (current + (backward ? -1 : 1) + windows.count) % windows.count
        windowCursor[target.processIdentifier] = next
        raiseWindow(next, of: target)

        if visible { refreshPanel() }
    }

    private func raiseWindow(_ index: Int, of app: NSRunningApplication) {
        let windows = Self.windows(for: app)
        guard windows.indices.contains(index) else { return }
        windowCursor[app.processIdentifier] = index
        app.activate(options: [.activateIgnoringOtherApps])
        _ = AXUIElementPerformAction(windows[index], kAXRaiseAction as CFString)
    }

    /// 通过辅助功能取该应用的可切换窗口。AX 列表按前后来，跳过无标题的面板。
    static func windows(for app: NSRunningApplication) -> [AXUIElement] {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXWindowsAttribute as CFString, &value
        ) == .success, let raw = value as? [AXUIElement] else { return [] }

        return raw.filter { window in
            var titleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                window, kAXTitleAttribute as CFString, &titleRef
            ) == .success else { return false }
            return (titleRef as? String)?.isEmpty == false
        }
    }

    static func windowTitle(_ window: AXUIElement) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            window, kAXTitleAttribute as CFString, &value
        ) == .success, let title = value as? String else { return "窗口" }
        return title
    }
}
