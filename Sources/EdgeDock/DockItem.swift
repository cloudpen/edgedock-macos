import AppKit

enum DockItemKind: Equatable {
    case app
    case launcher
    case downloads
    case trash
}

struct DockItem: Identifiable, Equatable {
    let id: String
    let name: String
    var icon: NSImage
    let bundleURL: URL?
    /// 应用包标识。同一个应用可能通过不同的包装路径出现（App Store 下载的包），
    /// 用 Bundle ID 才认得准。
    let bundleID: String?
    let runningApp: NSRunningApplication?
    let isFixed: Bool
    var kind: DockItemKind = .app

    var isRunning: Bool { runningApp != nil }
    var isSpecial: Bool { kind != .app }

    static func == (lhs: DockItem, rhs: DockItem) -> Bool {
        lhs.id == rhs.id && lhs.isRunning == rhs.isRunning
    }
}
