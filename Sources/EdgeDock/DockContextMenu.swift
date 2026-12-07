import AppKit

/// 复刻 macOS 程序坞图标的右键菜单。
///
/// 菜单措辞取自系统 Dock.app 的 `DockMenus.strings`，保证与原生一致；
/// 动作落到 EdgeDock 自己的应用体系：固定项、登录项、窗口与退出都作用于
/// 被右击的那个应用，而不是去操作已经隐藏的原生 Dock。
final class DockContextMenu: NSObject {

    static let shared = DockContextMenu()

    private override init() { super.init() }

    // MARK: - 构建

    func menu(for item: DockItem, modifiers: NSEvent.ModifierFlags) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        switch item.kind {
        case .app:
            buildAppMenu(menu, item: item, modifiers: modifiers)
        case .trash:
            buildTrashMenu(menu, item: item)
        case .downloads:
            buildDownloadsMenu(menu, item: item)
        case .launcher:
            buildLauncherMenu(menu, item: item)
        }
        return menu
    }

    private func buildAppMenu(_ menu: NSMenu, item: DockItem, modifiers: NSEvent.ModifierFlags) {
        let app = item.runningApp
        let option = modifiers.contains(.option)

        // 先放应用贡献到原生 Dock 的动态菜单（最近文件、新建文档等）。
        // 系统标准项（保留/登录/访达/简介/隐藏/退出…）由 EdgeDock 自己构建，
        // 这样才能带对勾状态、动作可靠，且不会与下方菜单重复。
        if let nodes = DockMenuBridge.shared.capture(
            bundleID: item.bundleID, name: item.name, runningApp: app
        ) {
            var addedDynamic = false
            for node in nodes where !Self.isStandardDockItem(node.title) {
                addBridgeNode(node, item: item, to: menu)
                addedDynamic = true
            }
            if addedDynamic { menu.addItem(.separator()) }
        }

        if let app {
            add("显示所有窗口", #selector(showAllWindows(_:)), item, to: menu)
            // 原生只在「隐藏」与「显示」之间取其一：窗口可见时给隐藏，已隐藏时给显示。
            if option {
                add("隐藏其他", #selector(hideApp(_:)), item, to: menu)
            } else if app.isHidden {
                add("显示“\(item.name)”", #selector(showApp(_:)), item, to: menu)
            } else {
                add("隐藏“\(item.name)”", #selector(hideApp(_:)), item, to: menu)
            }
            menu.addItem(.separator())
        } else {
            add("打开", #selector(openItem(_:)), item, to: menu)
        }

        add("显示简介", #selector(showInfo(_:)), item, to: menu)
        add("在访达中显示", #selector(showInFinder(_:)), item, to: menu)
        menu.addItem(.separator())

        // 原生风格：单一复选项「在程序坞中保留」，勾选表示常驻，
        // 点按即在「固定 ⇄ 取消固定」间切换。
        let keep = NSMenuItem(
            title: "在程序坞中保留",
            action: #selector(togglePinItem(_:)),
            keyEquivalent: ""
        )
        keep.target = self
        keep.representedObject = item
        keep.state = item.isFixed ? .on : .off
        menu.addItem(keep)

        let login = NSMenuItem(
            title: "登录时打开",
            action: #selector(toggleLoginItem(_:)),
            keyEquivalent: ""
        )
        login.target = self
        login.representedObject = item
        login.state = isLoginItem(item) ? .on : .off
        menu.addItem(login)

        if app != nil {
            menu.addItem(.separator())
            add(option ? "强制退出" : "退出", option ? #selector(forceQuitItem(_:)) : #selector(quitItem(_:)), item, to: menu)
        }
    }

    /// 原生 Dock 菜单里的系统标准项标题。这些项由 EdgeDock 自建，
    /// 桥接时过滤掉，避免重复、无对勾状态、以及桥接动作无效的问题。
    /// 标题随系统语言与版本变化（如「在访达中显示」/「在 Finder 中显示」、
    /// 「退出」/「退出“xxx”」），用关键词包含匹配更稳。
    private static func isStandardDockItem(_ title: String) -> Bool {
        let keywords = [
            "显示简介", "获取信息",            // Get Info
            "访达中显示", "Finder 中显示", "Finder中显示", // Show in Finder
            "程序坞中保留", "程序坞中移除", "Dock 中保留", "Dock 中移除", // Keep/Remove in Dock
            "登录时打开", "登录时启动",          // Open at Login
            "显示所有窗口",                     // Show All Windows
            "隐藏其他",                         // Hide Others
            "强制退出",                         // Force Quit
            "隐藏“", "显示“", "退出“",          // 带应用名的变体（中文弯引号）
            "Get Info", "Show in Finder", "Keep in Dock", "Remove from Dock",
            "Open at Login", "Show All Windows", "Hide Others", "Force Quit",
            "Hide \"", "Show \"", "Quit \""
        ]
        if keywords.contains(where: { title.contains($0) }) { return true }
        // 裸的「隐藏」「显示」「退出」及英文对应项：精确匹配，避免误伤应用自定义动作
        let bare = ["隐藏", "显示", "退出", "Hide", "Show", "Quit"]
        return bare.contains { title == $0 }
    }

    private func buildTrashMenu(_ menu: NSMenu, item: DockItem) {
        add("打开", #selector(openItem(_:)), item, to: menu)
        add("在访达中打开", #selector(showInFinder(_:)), item, to: menu)
        menu.addItem(.separator())
        add("清倒废纸篓", #selector(emptyTrash(_:)), item, to: menu)
    }

    private func buildDownloadsMenu(_ menu: NSMenu, item: DockItem) {
        add("打开", #selector(openItem(_:)), item, to: menu)
        add("在访达中打开", #selector(showInFinder(_:)), item, to: menu)
        add("显示简介", #selector(showInfo(_:)), item, to: menu)
    }

    private func buildLauncherMenu(_ menu: NSMenu, item: DockItem) {
        add("打开", #selector(openItem(_:)), item, to: menu)
    }

    private func add(_ title: String, _ action: Selector, _ item: DockItem, to menu: NSMenu) {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = item
        menu.addItem(entry)
    }

    /// 把桥接过来的原生菜单节点转成 NSMenuItem（含子菜单与分隔线）。
    private func addBridgeNode(_ node: DockMenuBridge.Node, item: DockItem, to menu: NSMenu) {
        if node.isSeparator {
            menu.addItem(.separator())
            return
        }
        let entry = NSMenuItem(title: node.title, action: #selector(invokeBridgeItem(_:)),
                               keyEquivalent: "")
        entry.target = self
        entry.isEnabled = node.enabled
        entry.representedObject = BridgePayload(item: item, path: node.path, titlePath: node.titlePath)
        // 子菜单里同样过滤系统标准项；全被过滤掉就不挂空子菜单
        let usableChildren = node.children.filter { !Self.isStandardDockItem($0.title) }
        if !usableChildren.isEmpty {
            let sub = NSMenu()
            sub.autoenablesItems = false
            for child in usableChildren { addBridgeNode(child, item: item, to: sub) }
            entry.submenu = sub
        }
        menu.addItem(entry)
    }

    /// 点击桥接菜单项：交给 DockMenuBridge 在原生菜单里执行对应动作。
    @objc private func invokeBridgeItem(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? BridgePayload else { return }
        DockMenuBridge.shared.invoke(
            bundleID: payload.item.bundleID,
            name: payload.item.name,
            runningApp: payload.item.runningApp,
            path: payload.path,
            titlePath: payload.titlePath
        )
    }

    /// 右键使用：携带应用与菜单项路径。
    private struct BridgePayload {
        let item: DockItem
        let path: [Int]
        let titlePath: [String]
    }

    // MARK: - 应用动作

    @objc private func openItem(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? DockItem else { return }
        if item.kind == .launcher {
            // 系统 Apps.app 无法唤出，弹出 EdgeDock 自建应用面板；锚点取当前鼠标位置。
            LauncherPanelController.shared.show(
                anchor: NSRect(origin: NSEvent.mouseLocation, size: .zero),
                edge: Settings.shared.edge
            )
            return
        }
        AppCollector.shared.launch(item)
    }

    @objc private func showInfo(_ sender: NSMenuItem) {
        guard let path = path(of: sender) else { return }
        Self.runScript("tell application \"Finder\" to open information window of (POSIX file \(Self.quoted(path)) as alias)")
    }

    @objc private func showInFinder(_ sender: NSMenuItem) {
        guard let path = path(of: sender) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func showAllWindows(_ sender: NSMenuItem) {
        guard let app = (sender.representedObject as? DockItem)?.runningApp else { return }
        app.unhide()
        app.activate(options: [.activateIgnoringOtherApps])
    }

    @objc private func hideApp(_ sender: NSMenuItem) {
        guard let app = (sender.representedObject as? DockItem)?.runningApp else { return }
        if sender.title == "隐藏其他" {
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0 != app }
                .forEach { $0.hide() }
        } else {
            app.hide()
        }
    }

    @objc private func showApp(_ sender: NSMenuItem) {
        guard let app = (sender.representedObject as? DockItem)?.runningApp else { return }
        app.unhide()
        app.activate(options: [.activateIgnoringOtherApps])
    }

    @objc private func quitItem(_ sender: NSMenuItem) {
        (sender.representedObject as? DockItem)?.runningApp?.terminate()
    }

    @objc private func forceQuitItem(_ sender: NSMenuItem) {
        (sender.representedObject as? DockItem)?.runningApp?.forceTerminate()
    }

    // MARK: - 固定 / 登录项

    /// 切换「在程序坞中保留」：常驻则取消固定，否则固定到 EdgeDock。
    /// 与设置面板的隐藏语义一致，走 hideApp/showApp 保证图标即时刷新。
    @objc private func togglePinItem(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? DockItem,
              let path = item.bundleURL?.path else { return }
        if item.isFixed {
            Settings.shared.hideApp(path)
        } else {
            Settings.shared.showApp(path)
        }
    }

    private func isLoginItem(_ item: DockItem) -> Bool {
        guard let path = item.bundleURL?.path else { return false }
        let output = Self.runScript("tell application \"System Events\" to get path of every login item") ?? ""
        return output.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == path }
    }

    @objc private func toggleLoginItem(_ sender: NSMenuItem) {
        guard let path = (sender.representedObject as? DockItem)?.bundleURL?.path else { return }
        let script: String
        if sender.state == .on {
            script = "tell application \"System Events\" to delete (every login item whose path is \(Self.quoted(path)))"
        } else {
            script = "tell application \"System Events\" to make new login item at end of login items with properties {path:\(Self.quoted(path)), hidden:false}"
        }
        Self.runScript(script)
    }

    // MARK: - 废纸篓

    @objc private func emptyTrash(_ sender: NSMenuItem) {
        Self.runScript("tell application \"Finder\" to empty trash")
    }

    // MARK: - 工具

    private func path(of sender: NSMenuItem) -> String? {
        (sender.representedObject as? DockItem)?.bundleURL?.path
    }

    /// AppleScript 字符串字面量：用 quoted form 的语法把路径包起来并转义。
    private static func quoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// 统一走 osascript 进程，避免 NSAppleScript 在主线程触发 TCC 弹窗时卡住菜单。
    @discardableResult
    private static func runScript(_ source: String) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", source]
        let output = Pipe()
        task.standardOutput = output
        task.standardError = Pipe()
        do {
            try task.run()
        } catch {
            return nil
        }
        task.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
