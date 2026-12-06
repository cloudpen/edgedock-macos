import AppKit

final class AppCollector {

    static let shared = AppCollector()

    func collect() -> [DockItem] {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.bundleURL != nil
        }

        // 用户主动移除的应用：即使进程仍在运行也不显示
        let hidden = Set(Settings.shared.hiddenAppPaths.map { Settings.normalizedPath($0) })
        // 访达常驻后台，是否显示由开关决定，与「是否运行」无关
        let showFinder = Settings.shared.showFinder

        var items: [DockItem] = []
        var usedPaths = Set<String>()

        for path in Settings.shared.fixedAppPaths {
            let url = URL(fileURLWithPath: path)
            let standardized = url.standardizedFileURL.path
            guard FileManager.default.fileExists(atPath: path),
                  !usedPaths.contains(standardized),
                  !hidden.contains(standardized),
                  showFinder || !Settings.isFinderPath(standardized) else { continue }
            usedPaths.insert(standardized)

            let bundle = Bundle(url: url)
            let name = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? url.deletingPathExtension().lastPathComponent
            let icon = Self.appIcon(for: path)
            let app = running.first { $0.bundleURL?.standardizedFileURL.path == standardized }

            items.append(DockItem(
                id: "fixed:\(standardized)",
                name: name,
                icon: icon,
                bundleURL: url,
                bundleID: bundle?.bundleIdentifier,
                runningApp: app,
                isFixed: true
            ))
        }

        for app in running {
            guard let url = app.bundleURL else { continue }
            let path = url.standardizedFileURL.path
            guard !usedPaths.contains(path),
                  !hidden.contains(path),
                  showFinder || !Settings.isFinderPath(path) else { continue }
            usedPaths.insert(path)

            let icon = Self.appIcon(for: path)
            items.append(DockItem(
                id: "run:\(path):\(app.processIdentifier)",
                name: app.localizedName ?? url.deletingPathExtension().lastPathComponent,
                icon: icon,
                bundleURL: url,
                bundleID: app.bundleIdentifier,
                runningApp: app,
                isFixed: false
            ))
        }

        // 应用图标按用户拖拽过的顺序排列；未记录的保持「常驻在前、运行中在后」的自然顺序
        let order = Settings.shared.appOrder
        if !order.isEmpty {
            var rank: [String: Int] = [:]
            for (position, path) in order.enumerated() where rank[path] == nil {
                rank[path] = position
            }
            items = items.enumerated()
                .map { (offset: $0.offset, item: $0.element) }
                .sorted { lhs, rhs in
                    let left = rank[lhs.item.bundleURL?.standardizedFileURL.path ?? ""] ?? Int.max
                    let right = rank[rhs.item.bundleURL?.standardizedFileURL.path ?? ""] ?? Int.max
                    return left == right ? lhs.offset < rhs.offset : left < right
                }
                .map { $0.item }
        }

        // 应用面板入口
        items.append(DockItem(
            id: "special:launcher",
            name: "应用面板",
            icon: Self.makeLauncherIcon(),
            bundleURL: nil,
            bundleID: nil,
            runningApp: nil,
            isFixed: false,
            kind: .launcher
        ))

        // 原生 Dock 末尾的两个固定项：下载目录与废纸篓
        let home = NSHomeDirectory()
        let downloadsPath = home + "/Downloads"
        let downloadsURL = URL(fileURLWithPath: downloadsPath)
        let downloadsIcon = NSWorkspace.shared.icon(forFile: downloadsPath)
        downloadsIcon.size = NSSize(width: 128, height: 128)
        items.append(DockItem(
            id: "special:downloads",
            name: "下载",
            icon: downloadsIcon,
            bundleURL: downloadsURL,
            bundleID: nil,
            runningApp: nil,
            isFixed: false,
            kind: .downloads
        ))

        let trashPath = home + "/.Trash"
        let trashURL = URL(fileURLWithPath: trashPath)
        let trashIcon = Self.makeTrashIcon(full: trashHasContent())
        items.append(DockItem(
            id: "special:trash",
            name: "废纸篓",
            icon: trashIcon,
            bundleURL: trashURL,
            bundleID: nil,
            runningApp: nil,
            isFixed: false,
            kind: .trash
        ))

        return items
    }

    /// 废纸篓是否有内容。macOS 对 ~/.Trash 有 TCC 保护，未获「完全磁盘访问」时列举会失败，
    /// 此时改用目录元数据判断：APFS 目录的 st_size 随条目线性增长，空目录恒为 64 字节。
    func trashState() -> Bool? {
        let path = NSHomeDirectory() + "/.Trash"
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: path) {
            return contents.contains { !$0.hasPrefix(".") }
        }
        var info = Darwin.stat()
        guard Darwin.lstat(path, &info) == 0 else { return nil }
        return info.st_size > 64
    }

    func trashHasContent() -> Bool {
        trashState() ?? trashKnownFullCache
    }

    /// 无法读取时记住的状态（例如刚通过本工具删过文件）。
    var trashKnownFullCache: Bool {
        get { UserDefaults.standard.bool(forKey: "EdgeDock.trashKnownFull") }
        set { UserDefaults.standard.set(newValue, forKey: "EdgeDock.trashKnownFull") }
    }

    /// 应用面板图标：优先用系统「应用程序」自身的图标，保持与系统面板一致；
    /// 系统组件缺失时退回程序化绘制的石墨底 3×3 方块。
    static func makeLauncherIcon() -> NSImage {
        if let url = launcherAppURL() {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 128, height: 128)
            return icon
        }

        let image = NSImage(size: NSSize(width: 128, height: 128))
        image.lockFocus()

        let background = NSBezierPath(
            roundedRect: NSRect(x: 8, y: 8, width: 112, height: 112),
            xRadius: 26,
            yRadius: 26
        )
        let gradient = NSGradient(colors: [
            NSColor(srgbRed: 0.31, green: 0.36, blue: 0.43, alpha: 1),
            NSColor(srgbRed: 0.13, green: 0.16, blue: 0.20, alpha: 1)
        ])
        gradient?.draw(in: background, angle: -75)
        NSColor(white: 1, alpha: 0.14).setStroke()
        background.lineWidth = 1.5
        background.stroke()

        let tile: CGFloat = 20
        let gap: CGFloat = 12
        let total = tile * 3 + gap * 2
        let start = (128 - total) / 2
        for row in 0..<3 {
            for column in 0..<3 {
                let rect = NSRect(
                    x: start + CGFloat(column) * (tile + gap),
                    y: start + CGFloat(row) * (tile + gap),
                    width: tile,
                    height: tile
                )
                let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
                NSColor(srgbRed: 0.93, green: 0.87, blue: 0.76, alpha: 0.95).setFill()
                path.fill()
            }
        }

        image.unlockFocus()
        return image
    }

    /// 加载系统原生废纸篓图标（与 Dock 同一套资源）
    static func makeTrashIcon(full: Bool) -> NSImage {
        let name = full ? "FullTrashIcon.icns" : "TrashIcon.icns"
        let base = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/"
        let image = NSImage(contentsOfFile: base + name)
            ?? NSWorkspace.shared.icon(forFile: NSHomeDirectory() + "/.Trash")
        image.size = NSSize(width: 128, height: 128)
        return image
    }

    func launch(_ item: DockItem) {
        if item.kind == .launcher {
            openSystemLauncher()
            return
        }
        // 下载目录与废纸篓：用 Finder 打开对应文件夹
        if item.isSpecial {
            if let url = item.bundleURL {
                NSWorkspace.shared.open(url)
            }
            return
        }

        guard let url = item.bundleURL else { return }
        // 统一走 openApplication：对已运行的应用会发送 open 事件，
        // 系统据此把最小化的窗口还原并激活；对新应用则直接启动。
        // 相比 activate()，这能正确处理「最小化后再点击图标恢复」的场景。
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] _, error in
            guard let self = self, error != nil else { return }
            // open 失败时退回直接激活，保证基本可用
            item.runningApp?.activate(options: [.activateIgnoringOtherApps])
        }
    }

    /// 取应用图标并去掉符号链接带来的别名箭头。
    ///
    /// macOS 26 起 /Applications/Safari.app 等系统应用是符号链接，指向 Cryptexes
    /// 里的真实包。NSWorkspace.icon(forFile:) 对符号链接会叠加一个黑色小箭头，
    /// 与系统 Dock/应用面板的图标不一致。解析到真实路径再取图标即可消除。
    static func appIcon(for path: String) -> NSImage {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let icon = NSWorkspace.shared.icon(forFile: resolved)
        icon.size = NSSize(width: 128, height: 128)
        return icon
    }

    /// 系统「应用程序」面板（macOS 26 起取代启动台）。
    static func launcherAppURL() -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.apps.launcher") {
            return url
        }
        let fallback = URL(fileURLWithPath: "/System/Applications/Apps.app", isDirectory: true)
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    /// 直接唤出系统应用面板，行为与点 Dock 里的启动台一致。
    func openSystemLauncher() {
        guard let url = Self.launcherAppURL() else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.open(url)
    }

    private var applicationCache: [(name: String, path: String)]?
    private var applicationCacheTime: Date?

    /// 可面向用户启动的应用（过滤后台代理、UI 元素与系统内部组件）。
    func installedApplications() -> [(name: String, path: String)] {
        if let cache = applicationCache, let time = applicationCacheTime,
           Date().timeIntervalSince(time) < 60 {
            return cache
        }

        let directories = [
            "/Applications",
            "/System/Applications",
            NSHomeDirectory() + "/Applications"
        ]
        var result: [String: String] = [:]
        for directory in directories {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            for filename in contents where filename.hasSuffix(".app") {
                let path = (directory as NSString).appendingPathComponent(filename)
                let name = (filename as NSString).deletingPathExtension
                guard result[name] == nil, Self.isUserFacingApplication(path) else { continue }
                result[name] = path
            }
        }

        let applications = result
            .map { (name: $0.key, path: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        applicationCache = applications
        applicationCacheTime = Date()
        return applications
    }

    /// 过滤后台程序、登录项和小型 UI 代理，只保留能正常打开的普通应用。
    private static func isUserFacingApplication(_ path: String) -> Bool {
        guard let bundle = Bundle(path: path), let info = bundle.infoDictionary else { return false }
        if let element = info["LSUIElement"] as? Bool, element { return false }
        if let element = info["LSUIElement"] as? String, element == "1" { return false }
        if let background = info["LSBackgroundOnly"] as? Bool, background { return false }
        if let type = info["CFBundlePackageType"] as? String, type != "APPL" { return false }
        return info["CFBundleName"] != nil || info["CFBundleDisplayName"] != nil
    }
}
