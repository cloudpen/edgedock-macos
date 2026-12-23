import AppKit
import ApplicationServices

/// 读取系统 Dock 上各应用的角标数字。
///
/// 系统没有公开 API 能查询别的应用的角标，但 Dock 进程的辅助功能树里，
/// 每个应用图标都带一个 `AXStatusLabel` 属性，内容正是那个红色角标上的文字
/// （例如微信新消息时的 “1”、邮件未读时的 “5”）。这里读它，再把结果按
/// 应用路径回填到 EdgeDock 的图标上。
final class BadgeReader {

    static let shared = BadgeReader()

    private var dockPID: pid_t = 0
    private var listElement: AXUIElement?
    /// 上一次读取失败的时间：Dock 刚好重启时不要去猛敲它。
    private var lastFailure = Date.distantPast
    /// 上一次的角标摘要，仅在变化时记一笔日志，便于定位"读到没画出"还是"没读到"。
    private var lastSummary = ""

    private init() {}

    private func log(_ text: String) {
        SystemDockController.shared.logEvent(text)
    }

    /// 是否具备读取条件（需要「辅助功能」授权）。
    var isAvailable: Bool { AXIsProcessTrusted() }

    /// 返回「Bundle ID（或退回路径） -> 角标文字」，没有角标的应用不出现在结果里。
    /// nil 表示「这次没读到（Dock 重启/无响应）」，调用方应保留上次结果，
    /// 不能当成空角标把图标上的数字抹掉。
    func read() -> [String: String]? {
        guard Settings.shared.showBadges, isAvailable else { return [:] }
        // 冷却期内返回 nil（保留旧角标），而不是空字典（清空角标）
        guard Date().timeIntervalSince(lastFailure) > 5 else { return nil }
        guard let items = dockItems() else {
            lastFailure = Date()
            log("角标读取失败：拿不到 Dock 列表")
            return nil
        }

        var result: [String: String] = [:]
        var summaryParts: [String] = []
        for item in items {
            guard let path = appPath(of: item),
                  let raw = string(item, "AXStatusLabel") else { continue }
            guard let text = BadgeReader.displayText(from: raw) else { continue }
            summaryParts.append("\(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)=\(text)")
            for key in BadgeReader.keys(forPath: path) {
                result[key] = text
            }
        }
        // 读到了就说明通信正常
        lastFailure = .distantPast
        let summary = summaryParts.sorted().joined(separator: ",")
        if summary != lastSummary {
            lastSummary = summary
            log("角标变化：\(summary.isEmpty ? "无" : summary)（Dock 项数=\(items.count)）")
        }
        return result
    }

    /// 一个应用包的查找键：Bundle ID 优先，路径兜底。
    /// 同一个应用可能以包装路径出现（App Store 下载的包在临时目录里有软链），
    /// 只按路径匹配会漏掉。
    static func keys(forPath path: String) -> [String] {
        var keys = ["path:" + Settings.normalizedPath(path)]
        if let id = Bundle(url: URL(fileURLWithPath: path))?.bundleIdentifier {
            keys.insert("id:" + id, at: 0)
        }
        return keys
    }

    static func lookupKey(for item: DockItem) -> String? {
        if let id = item.bundleID { return "id:" + id }
        guard let path = item.bundleURL?.path else { return nil }
        return "path:" + Settings.normalizedPath(path)
    }

    /// 把角标原文整理成适合画在图上的短文字。
    /// 系统里绝大多数应用写的是纯数字，少数会写 “99+” 或一段本地化文案。
    static func displayText(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 取第一段连续数字
        var digits = ""
        for character in trimmed {
            if character.isNumber {
                digits.append(character)
            } else if !digits.isEmpty {
                break
            }
        }
        guard !digits.isEmpty else { return "•" }
        if let value = Int(digits), value > 99 { return "99+" }
        return digits
    }

    // MARK: - Dock 辅助功能树

    /// Dock 图标所在的列表元素。Dock 重启后元素会失效，这里按进程号重建。
    private func dockList() -> AXUIElement? {
        guard let dock = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let pid = dock.processIdentifier
        if pid != dockPID || listElement == nil {
            dockPID = pid
            let app = AXUIElementCreateApplication(pid)
            // Dock 偶尔会卡住，超时短一点，宁可这次拿不到也不要拖住主线程
            AXUIElementSetMessagingTimeout(app, 0.3)
            listElement = (children(of: app) ?? []).first
        }
        return listElement
    }

    private func dockItems() -> [AXUIElement]? {
        guard let list = dockList() else { return nil }
        guard let items = children(of: list) else {
            // 缓存失效（Dock 重启或图标增删），下一次重建
            listElement = nil
            return nil
        }
        return items
    }

    private func children(of element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXChildrenAttribute as CFString, &value
        ) == .success else { return nil }
        return value as? [AXUIElement]
    }

    private func string(_ element: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, name as CFString, &value
        ) == .success else { return nil }
        return value as? String
    }

    /// Dock 项对应的应用路径；分隔符、文件夹等项没有 URL，会被跳过。
    private func appPath(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXURLAttribute as CFString, &value
        ) == .success else { return nil }
        guard let url = value as? URL else { return nil }
        let path = url.standardizedFileURL.path
        return path.hasSuffix(".app") ? path : nil
    }
}
