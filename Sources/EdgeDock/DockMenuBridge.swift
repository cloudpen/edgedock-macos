import AppKit
import ApplicationServices

/// 桥接应用在原生 Dock 中贡献的右键菜单（如 Skim 的最近文件、WPS 的最近文档/选项）。
///
/// 原理：macOS 应用的 Dock 菜单由应用自身通过 applicationDockMenu: 提供，
/// 只有 Dock 进程持有。这里用 AX 找到对应 Dock 图标 → AXShowMenu 展开 →
/// 递归读取 AXMenu 结构，转成 EdgeDock 自己的 NSMenu；点击时再次展开原生菜单，
/// 按菜单项路径 AXPress，交由应用执行真实动作。
/// 抓取失败（应用不在 Dock、未运行、无动态菜单）时返回 nil，由调用方回退到固定菜单。
final class DockMenuBridge {

    static let shared = DockMenuBridge()

    /// 菜单结构缓存：右键命中时直接用缓存渲染自绘菜单，不再 AXShowMenu，
    /// 从根本上消除"原生 Dock 位置闪一下"。缓存过期后再抓取刷新。
    private struct CachedMenu {
        let nodes: [Node]
        let time: Date
    }
    private var cache: [String: CachedMenu] = [:]
    private let cacheTTL: TimeInterval = 180

    private init() {}

    /// 菜单节点：对应一个 AXMenuItem，保留标题、启用状态、子菜单与相对层级。
    struct Node {
        let title: String
        let isSeparator: Bool
        let enabled: Bool
        var children: [Node]
        /// 从根菜单到该项的索引路径（点击时优先按标题匹配，索引作回退）。
        var path: [Int] = []
        /// 从根到该项的标题路径，用于重新展开后精确定位。
        var titlePath: [String] = []
    }

    // MARK: - 抓取

    /// 抓取指定应用在原生 Dock 的菜单。返回 nil 表示不可用。
    /// 命中缓存时直接返回、不展开原生菜单（零闪现）；缓存过期后再快速抓取刷新。
    func capture(bundleID: String?, name: String, runningApp: NSRunningApplication?) -> [Node]? {
        let key = bundleID ?? name
        if let cached = cache[key], Date().timeIntervalSince(cached.time) < cacheTTL {
            return cached.nodes
        }
        guard let nodes = fetchFresh(bundleID: bundleID, name: name, runningApp: runningApp),
              !nodes.isEmpty else { return nil }
        cache[key] = CachedMenu(nodes: nodes, time: Date())
        return nodes
    }

    /// 真正展开原生菜单抓取结构。用 AXShownMenuUIElement 直接定位菜单（~8ms），
    /// 抓取后立即 AXCancel 收起，把原生菜单可见时间压到最短。
    private func fetchFresh(bundleID: String?, name: String, runningApp: NSRunningApplication?) -> [Node]? {
        guard AXIsProcessTrusted() else { return nil }
        guard let dock = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.dock"
        }) else { return nil }

        let dockApp = AXUIElementCreateApplication(dock.processIdentifier)
        var listRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(dockApp, kAXChildrenAttribute as CFString, &listRef) == .success,
              let list = listRef as? [AXUIElement],
              let first = list.first else { return nil }
        var itemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(first, kAXChildrenAttribute as CFString, &itemsRef) == .success,
              let items = itemsRef as? [AXUIElement] else { return nil }

        // 匹配 Dock 图标：本地化名 / 运行中应用的本地化名 / bundle 名。
        var candidates: [String] = [name]
        if let localized = runningApp?.localizedName { candidates.append(localized) }
        if let bundleID {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                candidates.append(Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "")
                if let localized = Bundle(url: url)?.localizedInfoDictionary?["CFBundleName"] as? String {
                    candidates.append(localized)
                }
            }
        }
        candidates = candidates.filter { !$0.isEmpty }

        guard let icon = items.first(where: { el in
            let title = Self.string(el, kAXTitleAttribute)
            let subrole = Self.string(el, kAXSubroleAttribute)
            guard subrole == "AXApplicationDockItem" else { return false }
            return candidates.contains(title) || candidates.contains { title.contains($0) || $0.contains(title) }
        }) else { return nil }

        // 从关闭态展开：先确保没有遗留菜单。
        Self.closeAnyMenu()
        usleep(40_000)
        let showResult = AXUIElementPerformAction(icon, "AXShowMenu" as CFString)
        guard showResult == .success else { return nil }

        // 用图标的 AXShownMenuUIElement 直接拿到菜单（比遍历整棵 AX 树快得多）。
        var rootMenu: AXUIElement?
        for _ in 0..<30 {
            if let m = Self.rawAttr(icon, "AXShownMenuUIElement") {
                rootMenu = m as! AXUIElement
                break
            }
            usleep(2_000)
        }
        guard let rootMenu else {
            Self.closeAnyMenu()
            return nil
        }

        let nodes = Self.parse(menu: rootMenu, titlePath: [])
        // 展开后立刻收起原生菜单，只保留结构给 EdgeDock 自绘。
        Self.closeAnyMenu()
        return nodes.isEmpty ? nil : nodes
    }

    /// 使缓存失效（菜单动作执行后、或应用退出时调用）。
    func invalidate(bundleID: String?, name: String) {
        cache.removeValue(forKey: bundleID ?? name)
    }

    /// 原始 AX 属性读取（返回 CFTypeRef，供需要类型转换的属性使用）。
    private static func rawAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref
    }

    // MARK: - 结构解析

    private static func parse(menu: AXUIElement, titlePath: [String]) -> [Node] {
        var result: [Node] = []
        var idx = 0
        for child in Self.children(of: menu) {
            let role = Self.string(child, kAXRoleAttribute)
            if role == "AXMenuItem" {
                let title = Self.string(child, kAXTitleAttribute)
                let enabled = Self.bool(child, kAXEnabledAttribute)
                let myPath = titlePath + [title]
                var node = Node(
                    title: title,
                    isSeparator: title.isEmpty,
                    enabled: enabled,
                    children: [],
                    path: [idx],
                    titlePath: myPath
                )
                // 子菜单：AXMenuItem 的 children 里可能直接含 AXMenu
                for sub in Self.findMenus(in: child) {
                    node.children = parse(menu: sub, titlePath: myPath)
                }
                result.append(node)
                idx += 1
            } else if role == "AXMenu" {
                // 少数结构把子菜单直接挂在菜单下
                result.append(contentsOf: parse(menu: child, titlePath: titlePath))
                idx += 1
            }
        }
        return result
    }

    // MARK: - 点击

    /// 点击自绘菜单项：重新展开原生菜单 → 沿路径定位 → AXPress。
    func invoke(bundleID: String?, name: String, runningApp: NSRunningApplication?,
                path: [Int], titlePath: [String]) {
        guard AXIsProcessTrusted() else { return }
        guard let dock = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.dock"
        }) else { return }
        let dockApp = AXUIElementCreateApplication(dock.processIdentifier)
        guard let list = (Self.children(of: dockApp)).first else { return }
        let items = Self.children(of: list)

        var candidates: [String] = [name]
        if let localized = runningApp?.localizedName { candidates.append(localized) }
        if let bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            candidates.append(Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "")
            if let localized = Bundle(url: url)?.localizedInfoDictionary?["CFBundleName"] as? String {
                candidates.append(localized)
            }
        }
        candidates = candidates.filter { !$0.isEmpty }
        guard let icon = items.first(where: { el in
            let title = Self.string(el, kAXTitleAttribute)
            guard Self.string(el, kAXSubroleAttribute) == "AXApplicationDockItem" else { return false }
            return candidates.contains(title) || candidates.contains { title.contains($0) || $0.contains(title) }
        }) else { return }

        Self.closeAnyMenu()
        usleep(60_000)
        _ = AXUIElementPerformAction(icon, "AXShowMenu" as CFString)

        var target: AXUIElement?
        for _ in 0..<8 {
            usleep(60_000)
            if let root = Self.findMenus(in: dockApp).first {
                // 优先按标题路径定位（最近文件列表会变化，索引会漂移）；
                // 标题匹配失败时回退到捕获时的索引路径。
                target = Self.element(atTitles: titlePath, in: root)
                    ?? Self.element(atIndex: path, in: root)
                if target != nil { break }
            }
        }
        if let target {
            _ = AXUIElementPerformAction(target, "AXPress" as CFString)
        }
        Self.closeAnyMenu()
    }

    /// 按标题路径定位：逐层用标题精确匹配菜单项，匹配到子菜单则下钻。
    private static func element(atTitles titles: [String], in menu: AXUIElement) -> AXUIElement? {
        guard let title = titles.first else { return nil }
        let items = children(of: menu).filter { string($0, kAXRoleAttribute) == "AXMenuItem" }
        guard let item = items.first(where: { string($0, kAXTitleAttribute) == title }) else { return nil }
        if titles.count == 1 { return item }
        // 展开子菜单：AXMenuItem 下的 AXMenu 通常已挂载；必要时 AXPress 触发展开。
        var sub = findMenus(in: item).first
        if sub == nil {
            _ = AXUIElementPerformAction(item, "AXPress" as CFString)
            usleep(150_000)
            sub = findMenus(in: item).first
        }
        guard let sub else { return nil }
        return element(atTitles: Array(titles.dropFirst()), in: sub)
    }

    /// 按索引路径定位（回退方案）。
    private static func element(atIndex path: [Int], in menu: AXUIElement) -> AXUIElement? {
        guard let first = path.first else { return nil }
        let items = children(of: menu).filter { string($0, kAXRoleAttribute) == "AXMenuItem" }
        guard first < items.count else { return nil }
        let item = items[first]
        if path.count == 1 { return item }
        var sub = findMenus(in: item).first
        if sub == nil {
            _ = AXUIElementPerformAction(item, "AXPress" as CFString)
            usleep(150_000)
            sub = findMenus(in: item).first
        }
        guard let sub else { return item }
        return element(atIndex: Array(path.dropFirst()), in: sub)
    }

    // MARK: - AX 工具

    private static func children(of el: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success,
              let kids = ref as? [AXUIElement] else { return [] }
        return kids
    }

    private static func string(_ el: AXUIElement, _ attr: String) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return "" }
        return ref as? String ?? ""
    }

    /// 读取布尔型 AX 属性。kAXEnabledAttribute 等返回 CFBoolean，不能用字符串读。
    /// 读不到时默认返回 true，避免把正常项误判为禁用。
    private static func bool(_ el: AXUIElement, _ attr: String) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return true }
        if let b = ref as? Bool { return b }
        if let n = ref as? NSNumber { return n.boolValue }
        if let str = ref as? String { return str == "1" || str.lowercased() == "true" }
        return true
    }

    private static func findMenus(in el: AXUIElement) -> [AXUIElement] {
        var result: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            if depth > 6 { return }
            if string(e, kAXRoleAttribute) == "AXMenu" { result.append(e) }
            for k in children(of: e) { walk(k, depth + 1) }
        }
        walk(el, 0)
        return result
    }

    /// 关闭当前可能打开的任何原生菜单。
    /// 用 AXCancel 而非点击屏幕坐标：后者会把点击穿透到下方应用，
    /// 误触用户正在编辑的文档。AXCancel 只作用于菜单本身，无副作用。
    static func closeAnyMenu() {
        guard let dock = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.dock"
        }) else { return }
        let dockApp = AXUIElementCreateApplication(dock.processIdentifier)
        for menu in findMenus(in: dockApp) {
            _ = AXUIElementPerformAction(menu, "AXCancel" as CFString)
        }
    }
}
