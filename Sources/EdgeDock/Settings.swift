import Foundation
import AppKit

final class Settings {

    enum Edge: String {
        case left, right, bottom
    }

    enum Mode: String {
        case dock, panel
    }

    enum Alignment: String {
        case center, leading, trailing
    }

    static let shared = Settings()
    static let didChange = Notification.Name("EdgeDockSettingsDidChange")

    private let defaults = UserDefaults.standard

    private enum Key {
        static let edge = "EdgeDock.edge"
        static let mode = "EdgeDock.mode"
        static let fixedApps = "EdgeDock.fixedApps"
        static let autoHide = "EdgeDock.autoHide"
        static let magnification = "EdgeDock.magnification"
        static let initialized = "EdgeDock.initialized"
        static let dockThickness = "EdgeDock.dockThickness"
        static let dockThicknessAdopted = "EdgeDock.dockThicknessAdopted"
        static let dockLength = "EdgeDock.dockLength"
        static let panelThickness = "EdgeDock.panelThickness"
        static let panelLength = "EdgeDock.panelLength"
        static let panelLengthRatio = "EdgeDock.panelLengthRatio"
        static let panelAlignment = "EdgeDock.panelAlignment"
        static let dockSpacing = "EdgeDock.dockSpacing"
        static let avoidMaximized = "EdgeDock.avoidMaximized"
        static let backgroundOpacity = "EdgeDock.backgroundOpacity"
        static let showWindowPreviews = "EdgeDock.showWindowPreviews"
        static let showBadges = "EdgeDock.showBadges"
        static let showMediaControls = "EdgeDock.showMediaControls"
        static let hideSystemDock = "EdgeDock.hideSystemDock"
        static let useAppSwitcher = "EdgeDock.useAppSwitcher"
        static let switcherHideSystemDock = "EdgeDock.switcherHideSystemDock"
        static let appOrder = "EdgeDock.appOrder"
        static let hiddenApps = "EdgeDock.hiddenApps"
        static let showFinder = "EdgeDock.showFinder"
        static let launcherFolders = "EdgeDock.launcherFolders"
        static let minimizeToHide = "EdgeDock.minimizeToHide"
        static let windowAnimation = "EdgeDock.windowAnimation"
    }

    /// 应用面板里的程序文件夹：把多个应用归入一个文件夹，仿 macOS 15 启动台。
    struct LauncherFolder: Codable, Equatable, Identifiable {
        let id: UUID
        var name: String
        var appPaths: [String]

        init(id: UUID = UUID(), name: String, appPaths: [String] = []) {
            self.id = id
            self.name = name
            self.appPaths = appPaths
        }
    }

    private init() {
        if !defaults.bool(forKey: Key.initialized) {
            defaults.set(Self.defaultFixedAppPaths(), forKey: Key.fixedApps)
            defaults.set(true, forKey: Key.initialized)
        }
        // 旧版本的「移除访达」只写进隐藏名单，这里折算成显式开关，
        // 让设置面板里的开关与实际显示状态一致。
        if defaults.object(forKey: Key.showFinder) == nil,
           let finder = Self.finderAppPath,
           (defaults.stringArray(forKey: Key.hiddenApps) ?? [])
               .contains(Self.normalizedPath(finder)) {
            defaults.set(false, forKey: Key.showFinder)
        }
    }

    var edge: Edge {
        get { Edge(rawValue: defaults.string(forKey: Key.edge) ?? "") ?? .bottom }
        set { update(newValue.rawValue, forKey: Key.edge) }
    }

    var mode: Mode {
        get { Mode(rawValue: defaults.string(forKey: Key.mode) ?? "") ?? .dock }
        set { update(newValue.rawValue, forKey: Key.mode) }
    }

    var fixedAppPaths: [String] {
        get { defaults.stringArray(forKey: Key.fixedApps) ?? [] }
        set { update(newValue, forKey: Key.fixedApps) }
    }

    /// 用户主动从工具中移除的应用（存标准化后的应用包路径）。
    /// 这些应用即便进程在运行也不再出现在工具上，直到用户恢复。
    var hiddenAppPaths: [String] {
        get { defaults.stringArray(forKey: Key.hiddenApps) ?? [] }
        set { update(newValue, forKey: Key.hiddenApps) }
    }

    static func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    static var finderAppPath: String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder")?.path
    }

    static func isFinderPath(_ path: String) -> Bool {
        guard let finder = finderAppPath else { return false }
        return normalizedPath(path) == normalizedPath(finder)
    }

    func isHiddenApp(_ path: String) -> Bool {
        hiddenAppPaths.contains(Self.normalizedPath(path))
    }

    /// 是否在工具中显示访达。访达常驻后台，因此不能靠「是否运行」决定，
    /// 由这个开关单独控制；关闭后即使进程在跑也不显示。
    var showFinder: Bool {
        get {
            if let value = defaults.object(forKey: Key.showFinder) as? Bool { return value }
            return true
        }
        set {
            defaults.set(newValue, forKey: Key.showFinder)
            if newValue, let finder = Self.finderAppPath {
                let key = Self.normalizedPath(finder)
                defaults.set(
                    hiddenAppPaths.filter { $0 != key },
                    forKey: Key.hiddenApps
                )
                // 放在队首，与原生 Dock 的位置习惯一致
                var fixed = fixedAppPaths.filter { Self.normalizedPath($0) != key }
                fixed.insert(finder, at: 0)
                defaults.set(fixed, forKey: Key.fixedApps)
            }
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    /// 仅取消固定：应用退出后不再保留，但仍运行时会以「运行中应用」出现。
    func removeFixed(_ path: String) {
        let key = Self.normalizedPath(path)
        fixedAppPaths = fixedAppPaths.filter { Self.normalizedPath($0) != key }
    }

    /// 从工具中移除：取消固定并记入隐藏名单。
    /// 一次性写盘、只发一次通知，避免两次刷新造成闪动。
    func hideApp(_ path: String) {
        let key = Self.normalizedPath(path)
        var hidden = hiddenAppPaths
        if !hidden.contains(key) { hidden.append(key) }
        let fixed = fixedAppPaths.filter { Self.normalizedPath($0) != key }
        defaults.set(hidden, forKey: Key.hiddenApps)
        defaults.set(fixed, forKey: Key.fixedApps)
        // 访达另有显式开关，隐藏它时一并关掉，避免两套状态互相矛盾
        if Self.isFinderPath(path) { defaults.set(false, forKey: Key.showFinder) }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// 恢复到工具：移出隐藏名单并固定。
    func showApp(_ path: String) {
        let key = Self.normalizedPath(path)
        let hidden = hiddenAppPaths.filter { $0 != key }
        var fixed = fixedAppPaths
        if !fixed.contains(where: { Self.normalizedPath($0) == key }) { fixed.append(path) }
        defaults.set(hidden, forKey: Key.hiddenApps)
        defaults.set(fixed, forKey: Key.fixedApps)
        if Self.isFinderPath(path) { defaults.set(true, forKey: Key.showFinder) }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    var autoHide: Bool {
        get {
            if defaults.object(forKey: Key.autoHide) == nil { return true }
            return defaults.bool(forKey: Key.autoHide)
        }
        set { update(newValue, forKey: Key.autoHide) }
    }

    var magnification: Double {
        get {
            let value = defaults.double(forKey: Key.magnification)
            return value == 0 ? 1.7 : value
        }
        set { update(newValue, forKey: Key.magnification) }
    }

    /// Dock 背景的厚度，对应「正常尺寸图标 + 上下各 10pt 内边距」。
    /// 悬停放大时图标向上（向屏幕内侧）溢出背景，不再把整条背景撑高。
    var dockThickness: Double {
        get {
            let value = defaults.double(forKey: Key.dockThickness)
            return value == 0 ? 64 : min(max(value, 40), 200)
        }
        set { update(min(max(newValue, 40), 200), forKey: Key.dockThickness) }
    }

    /// 旧版本的厚度是按「放大后的图标」预留的（默认 96），所以背景上下空得厉害。
    /// 这里折算成「正常图标 + 20」，只做一次。
    func adoptLegacyDockThicknessIfNeeded() {
        guard defaults.object(forKey: Key.dockThicknessAdopted) == nil else { return }
        defaults.set(true, forKey: Key.dockThicknessAdopted)
        guard let legacy = defaults.object(forKey: Key.dockThickness) as? Double, legacy > 0 else { return }
        let icon = (legacy - 20) / max(magnification, 1)
        defaults.set(min(max(icon + 20, 40), 200), forKey: Key.dockThickness)
    }

    var dockLength: Double? {
        get { defaults.object(forKey: Key.dockLength) as? Double }
        set { update(newValue, forKey: Key.dockLength) }
    }

    var panelThickness: Double {
        get {
            let value = defaults.double(forKey: Key.panelThickness)
            return value == 0 ? 64 : value
        }
        set { update(newValue, forKey: Key.panelThickness) }
    }

    /// 面板沿边缘方向占所在屏幕对应边长的比例（0.2~1）。
    /// 存比例而不是绝对点数：内置屏与不同分辨率的外接屏边长不同，
    /// 绝对点数换到更高的屏幕上就会在两端留下大片空白。
    var panelLengthRatio: Double? {
        get { defaults.object(forKey: Key.panelLengthRatio) as? Double }
        set { update(newValue.map { min(max($0, 0.2), 1) }, forKey: Key.panelLengthRatio) }
    }

    /// 旧版本把面板长度存成绝对点数（例如内置屏上的 923pt），
    /// 换到 1080p 外接屏后两端各多出七八十点空白。这里按当前主屏折算成比例，只做一次。
    func adoptLegacyPanelLengthRatioIfNeeded() {
        guard defaults.object(forKey: Key.panelLengthRatio) == nil,
              let legacy = defaults.object(forKey: Key.panelLength) as? Double,
              legacy > 0 else { return }

        let screen = NSScreen.screens.first ?? NSScreen.main
        let base = edge == .bottom
            ? (screen?.frame.width ?? 1440)
            : (screen?.frame.height ?? 900)
        guard base > 0 else { return }

        defaults.set(min(max(legacy / base, 0.2), 1), forKey: Key.panelLengthRatio)
        defaults.removeObject(forKey: Key.panelLength)
    }

    var panelAlignment: Alignment {
        get { Alignment(rawValue: defaults.string(forKey: Key.panelAlignment) ?? "") ?? .center }
        set { update(newValue.rawValue, forKey: Key.panelAlignment) }
    }

    /// 面板形态下是否让最大化窗口避开面板（需要辅助功能权限）。
    var avoidMaximized: Bool {
        get {
            if defaults.object(forKey: Key.avoidMaximized) == nil { return true }
            return defaults.bool(forKey: Key.avoidMaximized)
        }
        set { update(newValue, forKey: Key.avoidMaximized) }
    }

    /// Dock 图标之间的间距。Dock 长度始终由「图标数 × (图标尺寸 + 间距)」决定，
    /// 拖拽两端即调整此间距，从而让长度随图标数量自然伸缩。
    var dockSpacing: Double {
        get {
            let value = defaults.double(forKey: Key.dockSpacing)
            return value == 0 ? 8 : value
        }
        set { update(min(max(newValue, 2), 28), forKey: Key.dockSpacing) }
    }

    /// 背景不透明度。1 表示保持毛玻璃原样，0 表示完全透明（只剩图标）。
    var backgroundOpacity: Double {
        get {
            if defaults.object(forKey: Key.backgroundOpacity) == nil { return 1.0 }
            return min(max(defaults.double(forKey: Key.backgroundOpacity), 0), 1)
        }
        set { update(min(max(newValue, 0), 1), forKey: Key.backgroundOpacity) }
    }

    /// 鼠标悬停在运行中的应用图标上时，是否弹出该应用的窗口缩略图。
    var showWindowPreviews: Bool {
        get {
            if defaults.object(forKey: Key.showWindowPreviews) == nil { return true }
            return defaults.bool(forKey: Key.showWindowPreviews)
        }
        set { update(newValue, forKey: Key.showWindowPreviews) }
    }

    /// 是否在应用图标右上角显示消息数量角标（读系统 Dock 的角标数字）。
    var showBadges: Bool {
        get {
            if defaults.object(forKey: Key.showBadges) == nil { return true }
            return defaults.bool(forKey: Key.showBadges)
        }
        set { update(newValue, forKey: Key.showBadges) }
    }

    /// 悬停在已打开的播放器图标上时，是否弹出播放控制按钮。
    var showMediaControls: Bool {
        get {
            if defaults.object(forKey: Key.showMediaControls) == nil { return true }
            return defaults.bool(forKey: Key.showMediaControls)
        }
        set { update(newValue, forKey: Key.showMediaControls) }
    }

    /// 是否接管系统原生 Dock：开启后原生 Dock 常隐，且鼠标贴边也不再唤出
    /// （含应用内全屏、原生全屏 Space）。退出 EdgeDock 时按备份自动还原。
    var hideSystemDock: Bool {
        get {
            if defaults.object(forKey: Key.hideSystemDock) == nil { return true }
            return defaults.bool(forKey: Key.hideSystemDock)
        }
        set { update(newValue, forKey: Key.hideSystemDock) }
    }

    /// 是否接管系统级 Cmd+Tab / Cmd+` 切换器。
    /// 用户已确认接受接管，默认开启；关闭时原生切换器完全不受影响。
    var useAppSwitcher: Bool {
        get {
            if defaults.object(forKey: Key.useAppSwitcher) == nil { return true }
            return defaults.bool(forKey: Key.useAppSwitcher)
        }
        set { update(newValue, forKey: Key.useAppSwitcher) }
    }

    /// 接管切换器时是否一并隐藏原生 Dock（避免全屏下原生 Dock 与切换器叠在一起）。
    /// 这是用户可选项：关闭时保留原有「隐藏系统 Dock」开关的独立状态。
    var switcherHideSystemDock: Bool {
        get {
            if defaults.object(forKey: Key.switcherHideSystemDock) == nil { return false }
            return defaults.bool(forKey: Key.switcherHideSystemDock)
        }
        set { update(newValue, forKey: Key.switcherHideSystemDock) }
    }

    /// 点击窗口最小化按钮时改为隐藏整个应用（等价 Command+H），不播放缩回 Dock 的动画。
    /// 需要辅助功能权限；默认开启，设置面板可随时关闭。
    var minimizeToHide: Bool {
        get {
            if defaults.object(forKey: Key.minimizeToHide) == nil { return true }
            return defaults.bool(forKey: Key.minimizeToHide)
        }
        set { update(newValue, forKey: Key.minimizeToHide) }
    }

    /// 标题栏红黄绿按钮与关闭/最小化快捷键的窗口动画：消失 Vacuum、出现 Glint。
    /// 需要辅助功能 + 屏幕录制权限；默认开启，设置面板可关闭。
    var windowAnimation: Bool {
        get {
            if defaults.object(forKey: Key.windowAnimation) == nil { return true }
            return defaults.bool(forKey: Key.windowAnimation)
        }
        set { update(newValue, forKey: Key.windowAnimation) }
    }

    // MARK: - 应用面板文件夹

    private static let folderDecoder = JSONDecoder()
    private static let folderEncoder = JSONEncoder()

    var launcherFolders: [LauncherFolder] {
        get {
            guard let data = defaults.data(forKey: Key.launcherFolders),
                  let folders = try? Self.folderDecoder.decode([LauncherFolder].self, from: data) else {
                return []
            }
            return folders
        }
        set {
            if let data = try? Self.folderEncoder.encode(newValue) {
                defaults.set(data, forKey: Key.launcherFolders)
            }
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    /// 取应用所在的文件夹（第一个包含该路径的文件夹）。
    func folderContaining(_ path: String) -> LauncherFolder? {
        let key = Self.normalizedPath(path)
        return launcherFolders.first { folder in
            folder.appPaths.contains { Self.normalizedPath($0) == key }
        }
    }

    /// 新建一个程序文件夹，返回其 id。名称重复时追加序号。
    @discardableResult
    func addLauncherFolder(name: String, appPaths: [String]) -> UUID {
        var folders = launcherFolders
        var finalName = name
        var suffix = 2
        while folders.contains(where: { $0.name == finalName }) {
            finalName = "\(name) \(suffix)"
            suffix += 1
        }
        let folder = LauncherFolder(name: finalName, appPaths: appPaths)
        folders.append(folder)
        launcherFolders = folders
        return folder.id
    }

    /// 把一个应用加入已有文件夹（若已在任一文件夹中则先从原文件夹移出）。
    func addApp(_ path: String, toFolderID id: UUID) {
        var folders = launcherFolders
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        let key = Self.normalizedPath(path)
        for i in folders.indices {
            folders[i].appPaths.removeAll { Self.normalizedPath($0) == key }
        }
        if let i = folders.firstIndex(where: { $0.id == id }) {
            folders[i].appPaths.append(path)
        }
        launcherFolders = folders
    }

    /// 从文件夹中移除一个应用；文件夹空了就删掉文件夹。
    func removeApp(_ path: String, fromFolderID id: UUID) {
        var folders = launcherFolders
        let key = Self.normalizedPath(path)
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].appPaths.removeAll { Self.normalizedPath($0) == key }
        if folders[index].appPaths.isEmpty { folders.remove(at: index) }
        launcherFolders = folders
    }

    func renameLauncherFolder(id: UUID, to name: String) {
        var folders = launcherFolders
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].name = name
        launcherFolders = folders
    }

    func deleteLauncherFolder(id: UUID) {
        launcherFolders = launcherFolders.filter { $0.id != id }
    }

    /// 用户拖拽后确定的应用图标顺序（存应用包路径）。
    /// 不在列表中的应用排在已记录项之后，按「常驻在前、运行中在后」的自然顺序。
    var appOrder: [String] {
        get { defaults.stringArray(forKey: Key.appOrder) ?? [] }
        set { update(newValue, forKey: Key.appOrder) }
    }

    /// 拖拽结束时写入顺序。不发通知：此时界面已经排好，再触发一次重建只会造成闪动。
    func commitAppOrder(_ paths: [String]) {
        defaults.set(paths, forKey: Key.appOrder)
    }

    func resetAppOrder() {
        defaults.removeObject(forKey: Key.appOrder)
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    func resetSizes() {
        defaults.removeObject(forKey: Key.dockLength)
        defaults.removeObject(forKey: Key.panelLength)
        defaults.removeObject(forKey: Key.panelLengthRatio)
        defaults.removeObject(forKey: Key.dockSpacing)
        defaults.set(64, forKey: Key.dockThickness)
        defaults.set(64, forKey: Key.panelThickness)
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func update(_ value: Any?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    static func defaultFixedAppPaths() -> [String] {
        let bundleIDs = [
            "com.apple.finder",
            "com.apple.Safari",
            "com.apple.Terminal",
            "com.apple.systempreferences"
        ]
        return bundleIDs.compactMap {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path
        }
    }
}
