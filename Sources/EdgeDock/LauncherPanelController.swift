import AppKit

/// 应用面板条目：应用或程序文件夹。
private enum LauncherItem {
    case app(name: String, path: String)
    case folder(Settings.LauncherFolder)

    /// 网格里用于唯一标识的 URL。文件夹用自定义 scheme，避免与真实应用路径混淆。
    var url: URL {
        switch self {
        case .app(_, let path):
            return URL(fileURLWithPath: path)
        case .folder(let folder):
            return URL(string: "edgedock-folder://\(folder.id.uuidString)")!
        }
    }

    var displayName: String {
        switch self {
        case .app(let name, _): return name
        case .folder(let folder): return folder.name
        }
    }

    /// 检索关键字：本地化名 + 英文文件名 + 中文拼音首字母 + 全拼。
    /// 例如「微信」可直接输入「微信」「weixin」或「wx」命中。
    var searchText: String {
        switch self {
        case .app(let name, let path):
            let english = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return "\(name) \(english) \(Self.pinyinKeys(for: name))".lowercased()
        case .folder(let folder):
            return "\(folder.name) \(Self.pinyinKeys(for: folder.name))".lowercased()
        }
    }

    /// 把中文名转成拼音首字母与全拼，供首字母检索使用。
    /// 用 CoreFoundation 的拉丁转写：先转带声调拼音，再去声调，按音节取首字母。
    private static func pinyinKeys(for text: String) -> String {
        let mutable = NSMutableString(string: text)
        guard CFStringTransform(mutable, nil, kCFStringTransformToLatin, false) else { return "" }
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let latin = (mutable as String).lowercased()
        let syllables = latin.split(whereSeparator: { $0 == " " || $0 == "-" })
        let initials = syllables.compactMap { $0.first }.map(String.init).joined()
        let full = syllables.joined()
        return "\(initials) \(full)"
    }
}

/// 右键菜单携带的对象：条目 + 可选的文件夹 id（用于「加入/移出文件夹」）。
private final class LauncherMenuObject: NSObject {
    let item: LauncherItem
    var folderID: UUID?
    init(_ item: LauncherItem, folderID: UUID? = nil) {
        self.item = item
        self.folderID = folderID
    }
}

/// 应用面板：EdgeDock 自带的「Launchpad」。
///
/// macOS 26 起系统移除了 Launchpad，Apps.app 是 LSUIElement 后台代理，
/// 无法用 NSWorkspace.open 唤出可见界面（实测返回 app=nil）。因此这里
/// 直接用 EdgeDock 已有的图标网格面板列出已安装应用，点击即启动。
///
/// 同时提供仿 macOS 15 启动台的程序文件夹：多个应用可归入一个文件夹，
/// 点击进入、右键管理；每个应用/文件夹都有对应的上下文菜单。
final class LauncherPanelController: NSObject {

    static let shared = LauncherPanelController()

    private let gridPanel = IconGridPanel()
    /// 当前层级的全部条目。
    private var allItems: [LauncherItem] = []
    /// 检索过滤后实际显示的条目，与网格 index 一一对应。
    private var items: [LauncherItem] = []
    /// 与 allItems 一一对应的网格内容，检索时直接筛选，避免重复读取图标。
    private var allEntries: [GridEntry] = []
    /// 非 nil 表示当前正浏览某个文件夹的内容。
    private var currentFolderID: UUID?
    /// 面板最近一次展示所用的锚点与边，供刷新时重建。
    private var currentAnchor: NSRect = .zero
    private var currentEdge: Settings.Edge = .left

    var panelFrame: NSRect? { gridPanel.isVisible ? gridPanel.frame : nil }

    func contains(_ point: NSPoint) -> Bool {
        gridPanel.contains(point)
    }

    override init() {
        super.init()
        gridPanel.onItemOpen = { [weak self] url in
            self?.open(url)
        }
        gridPanel.onItemRightClick = { [weak self] index, event in
            self?.showContextMenu(at: index, event: event)
        }
        gridPanel.onTitleClick = { [weak self] in
            guard let self, self.currentFolderID != nil else { return }
            self.currentFolderID = nil
            self.reloadAtRoot()
        }
    }

    // MARK: - 展示

    func toggle(anchor: NSRect, edge: Settings.Edge) {
        if gridPanel.isVisible {
            hide()
        } else {
            show(anchor: anchor, edge: edge)
        }
    }

    func show(anchor: NSRect, edge: Settings.Edge) {
        currentAnchor = anchor
        currentEdge = edge
        currentFolderID = nil
        reloadAtRoot()
    }

    /// 从根目录重建面板：已归入文件夹的应用不单列，文件夹本身作为一个条目。
    private func reloadAtRoot() {
        let folders = Settings.shared.launcherFolders
        let grouped = Set(folders.flatMap { $0.appPaths }.map { Settings.normalizedPath($0) })

        var displayed: [LauncherItem] = folders.map { .folder($0) }
        for app in AppCollector.shared.installedApplications() {
            guard !grouped.contains(Settings.normalizedPath(app.path)) else { continue }
            displayed.append(.app(name: app.name, path: app.path))
        }
        render(displayed, title: nil, emptyMessage: "没有找到应用程序")
    }

    private func openFolder(_ id: UUID) {
        guard let folder = Settings.shared.launcherFolders.first(where: { $0.id == id }) else { return }
        currentFolderID = id
        let items: [LauncherItem] = folder.appPaths.compactMap { path in
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            return .app(name: AppCollector.localizedAppName(at: path), path: path)
        }
        render(items, title: folder.name, emptyMessage: "文件夹为空")
    }

    private func render(_ items: [LauncherItem], title: String?, emptyMessage: String) {
        self.allItems = items
        self.items = items
        self.allEntries = items.map { item in
            let icon: NSImage
            switch item {
            case .app(_, let path):
                icon = AppCollector.appIcon(for: path)
                icon.size = NSSize(width: 160, height: 160)
            case .folder:
                icon = Self.folderIcon()
            }
            return GridEntry(name: item.displayName, icon: icon, url: item.url)
        }
        let panelTitle = title.map { "‹  返回   \($0)" }
        gridPanel.show(
            anchor: currentAnchor,
            edge: currentEdge,
            title: panelTitle,
            entries: allEntries,
            emptyMessage: emptyMessage,
            showsSearchField: true
        ) { [weak self] text in
            self?.applySearch(text)
        }
    }

    /// 按输入内容实时过滤当前层级的应用与文件夹。
    private func applySearch(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty {
            items = allItems
            gridPanel.updateEntries(allEntries, emptyMessage: "没有找到应用程序")
            return
        }
        let matched = zip(allItems, allEntries).filter { item, _ in
            item.searchText.contains(query)
        }
        items = matched.map { $0.0 }
        gridPanel.updateEntries(matched.map { $0.1 }, emptyMessage: "没有匹配的应用")
    }

    func hide() {
        gridPanel.hide()
        currentFolderID = nil
    }

    private static func folderIcon() -> NSImage {
        let path = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericFolderIcon.icns"
        let image = NSImage(contentsOfFile: path)
            ?? NSWorkspace.shared.icon(forFile: "/System/Library/CoreServices/Finder.app")
        image.size = NSSize(width: 160, height: 160)
        return image
    }

    // MARK: - 打开条目

    private func open(_ url: URL) {
        guard let item = items.first(where: { $0.url == url }) else { return }
        switch item {
        case .folder(let folder):
            openFolder(folder.id)
        case .app(_, let path):
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config) { _, error in
                guard error != nil else { return }
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            }
            hide()
        }
    }

    // MARK: - 右键菜单

    private func showContextMenu(at index: Int, event: NSEvent) {
        guard index < items.count else { return }
        let item = items[index]
        let menu = NSMenu()
        menu.autoenablesItems = false

        switch item {
        case .app:
            add("打开", #selector(openApp(_:)), item, to: menu)
            add("显示简介", #selector(showInfo(_:)), item, to: menu)
            add("在访达中显示", #selector(showInFinder(_:)), item, to: menu)
            menu.addItem(.separator())

            if currentFolderID != nil {
                add("从文件夹移除", #selector(removeFromFolder(_:)), item, to: menu)
            } else {
                let folders = Settings.shared.launcherFolders
                if folders.isEmpty {
                    add("新建文件夹…", #selector(createFolderWithApp(_:)), item, to: menu)
                } else {
                    let sub = NSMenu()
                    for folder in folders {
                        let entry = NSMenuItem(title: folder.name, action: #selector(addToFolder(_:)), keyEquivalent: "")
                        entry.target = self
                        entry.representedObject = LauncherMenuObject(item, folderID: folder.id)
                        sub.addItem(entry)
                    }
                    sub.addItem(.separator())
                    add("新建文件夹…", #selector(createFolderWithApp(_:)), item, to: sub)
                    let move = NSMenuItem(title: "加入文件夹", action: nil, keyEquivalent: "")
                    move.submenu = sub
                    menu.addItem(move)
                }
            }
            menu.addItem(.separator())

            let path = appPath(of: item)
            let pinned = Settings.shared.fixedAppPaths.contains { Settings.normalizedPath($0) == Settings.normalizedPath(path) }
            add(pinned ? "从程序坞中移除" : "在程序坞中保留",
                pinned ? #selector(unpinApp(_:)) : #selector(pinApp(_:)), item, to: menu)

        case .folder:
            add("打开", #selector(openFolderAction(_:)), item, to: menu)
            add("重命名…", #selector(renameFolder(_:)), item, to: menu)
            menu.addItem(.separator())
            add("解散文件夹", #selector(deleteFolder(_:)), item, to: menu)
        }

        NSMenu.popUpContextMenu(menu, with: event, for: gridPanel.hostView)
    }

    private func add(_ title: String, _ action: Selector, _ item: LauncherItem, to menu: NSMenu) {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = LauncherMenuObject(item)
        menu.addItem(entry)
    }

    // MARK: - 菜单动作

    private func item(of sender: NSMenuItem) -> LauncherItem? {
        (sender.representedObject as? LauncherMenuObject)?.item
    }

    private func appPath(of item: LauncherItem) -> String {
        if case .app(_, let path) = item { return path }
        return ""
    }

    @objc private func openApp(_ sender: NSMenuItem) {
        guard let item = item(of: sender) else { return }
        open(URL(fileURLWithPath: appPath(of: item)))
    }

    @objc private func showInfo(_ sender: NSMenuItem) {
        guard let item = item(of: sender) else { return }
        let path = appPath(of: item)
        Self.runScript("tell application \"Finder\" to open information window of (POSIX file \(Self.quoted(path)) as alias)")
    }

    @objc private func showInFinder(_ sender: NSMenuItem) {
        guard let item = item(of: sender) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: appPath(of: item))])
    }

    @objc private func pinApp(_ sender: NSMenuItem) {
        guard let item = item(of: sender) else { return }
        Settings.shared.showApp(appPath(of: item))
    }

    @objc private func unpinApp(_ sender: NSMenuItem) {
        guard let item = item(of: sender) else { return }
        Settings.shared.removeFixed(appPath(of: item))
    }

    @objc private func addToFolder(_ sender: NSMenuItem) {
        guard let obj = sender.representedObject as? LauncherMenuObject,
              let folderID = obj.folderID else { return }
        Settings.shared.addApp(appPath(of: obj.item), toFolderID: folderID)
        refresh()
    }

    @objc private func createFolderWithApp(_ sender: NSMenuItem) {
        guard let item = item(of: sender) else { return }
        let path = appPath(of: item)
        promptFolderName(defaultName: "新建文件夹") { [weak self] name in
            guard let name, let self else { return }
            Settings.shared.addLauncherFolder(name: name, appPaths: [path])
            self.refresh()
        }
    }

    @objc private func removeFromFolder(_ sender: NSMenuItem) {
        guard let item = item(of: sender), let folderID = currentFolderID else { return }
        Settings.shared.removeApp(appPath(of: item), fromFolderID: folderID)
        refresh()
    }

    @objc private func openFolderAction(_ sender: NSMenuItem) {
        guard let item = item(of: sender), case .folder(let folder) = item else { return }
        openFolder(folder.id)
    }

    @objc private func renameFolder(_ sender: NSMenuItem) {
        guard let item = item(of: sender), case .folder(let folder) = item else { return }
        promptFolderName(defaultName: folder.name) { [weak self] name in
            guard let name, let self else { return }
            Settings.shared.renameLauncherFolder(id: folder.id, to: name)
            self.refresh()
        }
    }

    @objc private func deleteFolder(_ sender: NSMenuItem) {
        guard let item = item(of: sender), case .folder(let folder) = item else { return }
        Settings.shared.deleteLauncherFolder(id: folder.id)
        refresh()
    }

    /// 操作完成后按当前层级刷新面板。
    private func refresh() {
        if let folderID = currentFolderID {
            openFolder(folderID)
        } else {
            reloadAtRoot()
        }
    }

    // MARK: - 工具

    private func promptFolderName(defaultName: String, completion: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = "程序文件夹"
        alert.informativeText = "输入文件夹名称："
        alert.alertStyle = .informational
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = defaultName
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { completion(nil); return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        completion(name.isEmpty ? nil : name)
    }

    private static func quoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    @discardableResult
    private static func runScript(_ source: String) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", source]
        let output = Pipe()
        task.standardOutput = output
        task.standardError = Pipe()
        do { try task.run() } catch { return nil }
        task.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
