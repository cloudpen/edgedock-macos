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
    /// 递归扫描三大应用目录（含 Utilities 等子目录），按解析符号链接后的真实路径去重。
    func installedApplications() -> [(name: String, path: String)] {
        if let cache = applicationCache, let time = applicationCacheTime,
           Date().timeIntervalSince(time) < 60 {
            return cache
        }

        let roots = [
            "/Applications",
            "/System/Applications",
            NSHomeDirectory() + "/Applications"
        ]
        // 真实路径 -> 用于展示/打开的路径（保留用户可见的符号链接路径）
        var byRealPath: [String: String] = [:]
        for root in roots {
            Self.enumerateApps(in: root, into: &byRealPath)
        }

        let applications = byRealPath.values
            .map { (name: Self.localizedAppName(at: $0), path: $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        applicationCache = applications
        applicationCacheTime = Date()
        return applications
    }

    /// 递归枚举目录下的 .app，跳过 bundle 内部，避免遗漏 Utilities 等子目录中的应用。
    private static func enumerateApps(in root: String, into result: inout [String: String]) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root),
              let enumerator = fm.enumerator(
                at: URL(fileURLWithPath: root),
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
              ) else { return }
        for case let url as URL in enumerator {
            let path = url.standardizedFileURL.path
            // 双保险：即便枚举器进入了某个 .app 内部，也不把它当成独立应用
            if path.contains(".app/") { continue }
            guard url.pathExtension.lowercased() == "app",
                  isUserFacingApplication(path) else { continue }
            let real = url.resolvingSymlinksInPath().standardizedFileURL.path
            if result[real] == nil { result[real] = path }
        }
    }

    /// 读取面向用户显示的本地化应用名。
    /// macOS 26 起系统应用把本地化名放在 InfoPlist.loctable（按语言代码分组），
    /// localizedInfoDictionary 在部分情形下读不到，故优先自行解析 loctable。
    static func localizedAppName(at path: String) -> String {
        let filename = (path as NSString).deletingPathExtension
        guard let bundle = Bundle(path: appBundlePath(for: path)) else { return filename }

        // 1. macOS 26+ 的 InfoPlist.loctable
        // loctable 里混有 LocProvenance 等非字符串元数据，不能直接整体强转为
        // [String: [String: String]]，须逐层用 Any 过渡再取目标键。
        let loctable = bundle.bundleURL
            .appendingPathComponent("Contents/Resources/InfoPlist.loctable")
        if let table = NSDictionary(contentsOf: loctable) as? [String: Any] {
            for language in preferredLoctableKeys() {
                guard let perLanguage = table[language] as? [String: Any] else { continue }
                for nameKey in ["CFBundleDisplayName", "CFBundleName"] {
                    if let name = perLanguage[nameKey] as? String, !name.isEmpty { return name }
                }
            }
        }

        // 2. 传统 .lproj/InfoPlist.strings
        if let localized = bundle.localizedInfoDictionary {
            for nameKey in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = localized[nameKey] as? String, !name.isEmpty { return name }
            }
        }

        // 3. Info.plist 原始值
        if let info = bundle.infoDictionary {
            for nameKey in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = info[nameKey] as? String, !name.isEmpty { return name }
            }
        }

        // 4. 兜底：Finder 显示名或文件名
        let display = FileManager.default.displayName(atPath: path)
        return display.isEmpty ? filename : display
    }

    /// 把系统的语言标签（zh-Hans-CN 等）映射到 loctable 使用的键（zh_CN 等）。
    private static func preferredLoctableKeys() -> [String] {
        var keys: [String] = []
        for language in Locale.preferredLanguages {
            if language.hasPrefix("zh-Hans") {
                keys.append("zh_CN")
            } else if language.hasPrefix("zh-Hant") {
                keys.append(language.contains("HK") ? "zh_HK" : "zh_TW")
            } else {
                keys.append(language.replacingOccurrences(of: "-", with: "_"))
            }
        }
        // 兜底语言，保证 en 应用与简体环境总能取到名字
        keys.append(contentsOf: ["en", "zh_CN"])
        return keys
    }

    /// 判断是否为可展示、可点击打开的应用包。
    ///
    /// 应用面板等同系统「应用程序」：菜单栏工具（LSUIElement=true，如用户自行开发的
    /// EdgeDock、Vorssaint 等）也应列出——它们有完整界面、可被用户主动打开，只是不
    /// 出现在 Dock/切换器里。此前把这些一律排除，导致这类应用看不到。
    /// 只排除真正的纯后台守护（LSBackgroundOnly，无任何界面、无法被用户直接打开）。
    private static func isUserFacingApplication(_ path: String) -> Bool {
        // WrappedBundle 结构（如 WeRead）：外层 .app 无 Contents/Info.plist，
        // 真正的信息在 WrappedBundle 指向的内层 bundle 里。
        let effectivePath = Self.appBundlePath(for: path)
        guard let bundle = Bundle(path: effectivePath), let info = bundle.infoDictionary else { return false }
        if let background = info["LSBackgroundOnly"] as? Bool, background { return false }
        if let background = info["LSBackgroundOnly"] as? String, background == "1" { return false }
        if let type = info["CFBundlePackageType"] as? String, type != "APPL" { return false }
        return info["CFBundleName"] != nil || info["CFBundleDisplayName"] != nil
    }

    /// 解析 WrappedBundle 结构：外层 .app/Contents/Info.plist 不存在时，
    /// 通过 .app/WrappedBundle 符号链接找到真正存放 Info.plist 的内层 bundle
    /// （如 WeRead.app：WrappedBundle -> Wrapper/WeRead.app）。
    private static func appBundlePath(for path: String) -> String {
        let info = (path as NSString).appendingPathComponent("Contents/Info.plist")
        if FileManager.default.fileExists(atPath: info) { return path }
        let wrapper = (path as NSString).appendingPathComponent("WrappedBundle")
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: wrapper) else {
            return path
        }
        let base = (wrapper as NSString).deletingLastPathComponent
        let resolved = (base as NSString).appendingPathComponent(destination)
        return FileManager.default.fileExists(
            atPath: (resolved as NSString).appendingPathComponent("Contents/Info.plist")
        ) ? resolved : path
    }
}
