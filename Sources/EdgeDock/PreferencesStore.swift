import AppKit
import Combine
import ApplicationServices

/// 设置面板中的一个应用条目（固定应用 / 已隐藏应用）。
struct AppEntry: Identifiable {
    let path: String
    let name: String

    var id: String { path }

    /// 图标按需加载：菜单项只用到名称时不必为几十个应用解出图标。
    var icon: NSImage { Self.icon(path: path) }

    init(path: String) {
        self.path = path
        self.name = Self.displayName(path: path)
    }

    private static func displayName(path: String) -> String {
        let url = URL(fileURLWithPath: path)
        if let bundle = Bundle(url: url) {
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String {
                return name
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String {
                return name
            }
        }
        return url.deletingPathExtension().lastPathComponent
    }

    /// 图标加载较贵且条目会反复重建，按路径缓存。
    private static var iconCache: [String: NSImage] = [:]

    private static func icon(path: String) -> NSImage {
        if let cached = iconCache[path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: 64, height: 64)
        iconCache[path] = image
        return image
    }
}

/// 面板展示用的设置快照。真实值始终存在 `Settings`，
/// 这里只负责把变化转成 SwiftUI 可观察的发布事件。
struct PreferencesSnapshot {
    var edge: Settings.Edge = .bottom
    var mode: Settings.Mode = .dock
    var alignment: Settings.Alignment = .center
    var autoHide = true
    var avoidMaximized = true
    var magnification: Double = 1.7
    var backgroundOpacity: Double = 1.0
    var showFinder = true
    var showWindowPreviews = true
    var showBadges = true
    var showMediaControls = true
    var hideSystemDock = false
    var useAppSwitcher = false
    var switcherHideSystemDock = false
    var minimizeToHide = true
    var windowAnimation = true
    var launchAtLogin = false
    var screenCaptureAllowed = false
    var fixedApps: [AppEntry] = []
    var hiddenApps: [AppEntry] = []
    var accessibilityTrusted = false
}

final class PreferencesStore: ObservableObject {

    static let shared = PreferencesStore()

    @Published private(set) var snapshot = PreferencesSnapshot()
    /// 开机启动设置失败时的提示（由设置面板展示）。
    @Published var loginItemError: String?

    private var observers: [NSObjectProtocol] = []

    private init() {
        refresh()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: Settings.didChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        })
        // 辅助功能授权在系统设置里完成，回到本应用时刷新一次状态
        observers.append(center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        })
    }

    func refresh() {
        let settings = Settings.shared
        var next = PreferencesSnapshot()
        next.edge = settings.edge
        next.mode = settings.mode
        next.alignment = settings.panelAlignment
        next.autoHide = settings.autoHide
        next.avoidMaximized = settings.avoidMaximized
        next.magnification = settings.magnification
        next.backgroundOpacity = settings.backgroundOpacity
        next.showFinder = settings.showFinder
        next.showWindowPreviews = settings.showWindowPreviews
        next.showBadges = settings.showBadges
        next.showMediaControls = settings.showMediaControls
        next.hideSystemDock = settings.hideSystemDock
        next.useAppSwitcher = settings.useAppSwitcher
        next.switcherHideSystemDock = settings.switcherHideSystemDock
        next.minimizeToHide = settings.minimizeToHide
        next.windowAnimation = settings.windowAnimation
        next.launchAtLogin = LoginItemController.isEnabled
        next.screenCaptureAllowed = CGPreflightScreenCaptureAccess()
        next.fixedApps = settings.fixedAppPaths.map { AppEntry(path: $0) }
        next.hiddenApps = settings.hiddenAppPaths
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { AppEntry(path: $0) }
        next.accessibilityTrusted = AXIsProcessTrusted()
        snapshot = next
    }

    /// 尚未授权的应用（未出现在列表中）。
    func addableApplications() -> [AppEntry] {
        let existing = Set(Settings.shared.fixedAppPaths.map { Settings.normalizedPath($0) })
        return AppCollector.shared.installedApplications()
            .filter { !existing.contains(Settings.normalizedPath($0.path)) }
            .map { AppEntry(path: $0.path) }
    }

    static func requestAccessibility() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    /// 窗口缩略图要用 CGWindowListCreateImage 取画面，需要「屏幕录制」权限。
    static func requestScreenRecording() {
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
    }
}
