import AppKit

/// 下载目录堆叠面板：像原生 Dock 一样贴边弹出，网格浏览，点击即打开。
final class DownloadsStackController {

    static let shared = DownloadsStackController()

    private let gridPanel = IconGridPanel()

    private(set) var folderURL: URL?

    var panelFrame: NSRect? { gridPanel.isVisible ? gridPanel.frame : nil }

    func contains(_ point: NSPoint) -> Bool {
        gridPanel.contains(point)
    }

    func toggle(anchor: NSRect, edge: Settings.Edge, folder: URL) {
        if gridPanel.isVisible {
            gridPanel.hide()
        } else {
            show(anchor: anchor, edge: edge, folder: folder)
        }
    }

    func show(anchor: NSRect, edge: Settings.Edge, folder: URL) {
        folderURL = folder
        let listing = Self.listing(in: folder)
        gridPanel.show(
            anchor: anchor,
            edge: edge,
            title: FileManager.default.displayName(atPath: folder.path),
            entries: listing.entries,
            emptyMessage: listing.message
        )
    }

    func hide() {
        gridPanel.hide()
    }

    // MARK: - 数据

    struct Listing {
        var entries: [GridEntry]
        var message: String
    }

    static func listing(in folder: URL) -> Listing {
        guard FileManager.default.fileExists(atPath: folder.path) else {
            return Listing(entries: [], message: "下载文件夹不存在")
        }

        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )
        } catch {
            return Listing(entries: [], message: "无法读取下载文件夹\n请在「系统设置 → 隐私与安全性 →\n文件与文件夹」中允许 EdgeDock")
        }

        if urls.isEmpty {
            return Listing(entries: [], message: "下载文件夹为空")
        }

        let sorted = urls.sorted { lhs, rhs in
            let left = (try? lhs.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            let right = (try? rhs.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            if left != right { return left > right }
            return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
        }

        let entries: [GridEntry] = sorted.prefix(200).map { url in
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 160, height: 160)
            return GridEntry(
                name: FileManager.default.displayName(atPath: url.path) ?? url.lastPathComponent,
                icon: icon,
                url: url
            )
        }
        return Listing(entries: entries, message: "下载文件夹为空")
    }
}
