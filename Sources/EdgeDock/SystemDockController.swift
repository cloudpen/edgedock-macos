import Foundation
import AppKit
import CoreFoundation

/// 接管系统原生 Dock 的显示状态。
///
/// 目标：原生 Dock 常驻隐藏，**鼠标贴到屏幕边缘也不会把它拉出来**——
/// 全屏（应用内全屏、原生全屏 Space）时尤其明显。
///
/// 关键认知（macOS 26/27 实测）：**没有哪个偏好键能压住侧边 Dock 的边缘唤出**。
/// `autohide-delay` 只管底部 Dock；`workspaces-edge-delay` 写满一天，侧边照样秒出。
/// 剩下的可靠手段是事件层拦截：在 Dock 那一侧吞掉鼠标移动事件，
/// 边缘唤出无从触发——这比冻结 Dock 进程安全得多（冻结会让 Cmd+Tab 界面、
/// Mission Control、拖入 Dock 全部失灵，是全系统级的破坏）。
///
/// **不改动 Dock 的所在边缘**：原生 Dock 与 EdgeDock 保持同侧（用户设置为左即左），
/// 系统最小化动画的方向才与 EdgeDock 一致。
///
/// 改动前先备份用户原有的值（含「原本不存在」的情况），关闭开关或退出
/// EdgeDock 时原样写回，避免把别人的原生 Dock 永久藏掉。
///
/// 读写走 `UserDefaults(suiteName:)`（进程内，不 spawn 子进程），并直接对
/// Dock 进程发 SIGTERM 让它重载偏好。
final class SystemDockController {

    static let shared = SystemDockController()

    private let domain = "com.apple.dock"
    private let defaults = UserDefaults.standard

    /// 受控键及各自的偏好类型（写回时要带对类型）。
    private enum Kind { case flag, number, text }
    private let keys: [(name: String, kind: Kind)] = [
        ("autohide", .flag),
        ("autohide-delay", .number),
        ("autohide-time-modifier", .number),
        ("workspaces-edge-delay", .number),
        ("hidden-is-suppressed", .flag),
    ]

    /// 备份：键名 → 原值字符串；以及键名 → 原本是否存在。
    private let backupValuesKey = "EdgeDock.systemDockBackup"
    private let backupExistsKey = "EdgeDock.systemDockBackupExists"

    /// 贴边唤出延迟（秒）。一天足够长：正常操作不可能触发。
    private let edgeDelay = "86400"

    /// 是否处于「已接管」状态（隐藏开关打开且偏好已写入）。
    private var engaged = false

    private init() {}

    /// 与设置项对齐。幂等：状态已一致时什么都不做（不会无谓重启 Dock）。
    func sync(enabled: Bool) {
        if enabled {
            engaged = true
            if isApplied && isDesiredState {
                // 偏好已是目标态：不必再动 Dock，但探针必须照常挂上，
                // 否则会出现「以为在观测、其实没跑」的空档。
                startProbe()
                return
            }
            enable()
        } else {
            restore()
            stopProbe()
        }
    }

    /// 全屏期间是否需要拦下原生 Dock 的边缘唤出。
    ///
    /// 事件层拦截已证实无效（侧边热区由 WindowServer 经 Mach 消息直推 Dock，
    /// 不经过 `mouseMoved` 事件），因此这里不再做任何动作——压制全部交给
    /// `hidden-is-suppressed` 偏好键在 Dock 启动时生效。
    func setFullscreenFrozen(_ frozen: Bool) {
        // 保留接口以兼容调用点；实际压制由偏好键完成。
    }

    /// 已接管（备份完整存在）即视为处于「隐藏」状态。
    private var isApplied: Bool {
        guard let values = defaults.dictionary(forKey: backupValuesKey) as? [String: String],
              !values.isEmpty else { return false }
        let exists = defaults.dictionary(forKey: backupExistsKey) as? [String: Bool] ?? [:]
        return keys.allSatisfy { exists[$0.name] != nil }
    }

    /// 原生偏好是否仍是「常隐 + 边缘延迟拉满 + 隐藏态被抑制」。
    private var isDesiredState: Bool {
        read("autohide") == "1"
            && read("autohide-delay") == edgeDelay
            && read("workspaces-edge-delay") == edgeDelay
            && read("hidden-is-suppressed") == "1"
    }

    // MARK: - Apply / Restore

    private func enable() {
        if !isApplied { backup() }
        engaged = true
        write("autohide", flag: true)
        write("autohide-delay", number: edgeDelay)
        write("autohide-time-modifier", number: "0")
        write("workspaces-edge-delay", number: edgeDelay)
        // 「隐藏态被抑制」：Dock 处于隐藏时不再响应唤出请求。
        write("hidden-is-suppressed", flag: true)
        restartDock()
        startProbe()
    }

    private func backup() {
        var values: [String: String] = [:]
        var exists: [String: Bool] = [:]
        for (name, _) in keys {
            if let value = read(name) {
                values[name] = value
                exists[name] = true
            } else {
                exists[name] = false
            }
        }
        defaults.set(values, forKey: backupValuesKey)
        defaults.set(exists, forKey: backupExistsKey)
    }

    private func restore() {
        guard isApplied else { return }
        let values = defaults.dictionary(forKey: backupValuesKey) as? [String: String] ?? [:]
        let exists = defaults.dictionary(forKey: backupExistsKey) as? [String: Bool] ?? [:]

        for (name, kind) in keys {
            guard exists[name] == true, let value = values[name] else {
                // 原本没有这个键：删掉，恢复到系统默认行为。
                delete(name)
                continue
            }
            switch kind {
            case .flag:
                write(name, flag: value == "1" || value.lowercased() == "true")
            case .number:
                write(name, number: value)
            case .text:
                write(name, text: value)
            }
        }

        defaults.removeObject(forKey: backupValuesKey)
        defaults.removeObject(forKey: backupExistsKey)
        stopProbe()
        engaged = false
        restartDock()
    }

    // MARK: - preferences helpers

    /// 原生 Dock 的偏好域（进程内读写，不再 spawn `defaults` 子进程）。
    private func dockDefaults() -> UserDefaults? {
        UserDefaults(suiteName: domain)
    }

    private func read(_ key: String) -> String? {
        guard let value = dockDefaults()?.object(forKey: key) else { return nil }
        if let number = value as? NSNumber {
            // 布尔在 NSNumber 里也是数字，先按类型 ID 分流。
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "1" : "0"
            }
            let double = number.doubleValue
            // 整数不要写成 "86400.0"，否则写回时类型会漂。
            return double == double.rounded() ? String(Int(double)) : String(double)
        }
        if let text = value as? String { return text }
        return nil
    }

    private func write(_ key: String, flag: Bool) {
        guard let prefs = dockDefaults() else { return }
        prefs.set(flag, forKey: key)
        prefs.synchronize()
    }

    private func write(_ key: String, number: String) {
        guard let prefs = dockDefaults(), let value = Double(number) else { return }
        prefs.set(NSNumber(value: value), forKey: key)
        prefs.synchronize()
    }

    private func write(_ key: String, text: String) {
        guard let prefs = dockDefaults() else { return }
        prefs.set(text, forKey: key)
        prefs.synchronize()
    }

    private func delete(_ key: String) {
        guard let prefs = dockDefaults() else { return }
        prefs.removeObject(forKey: key)
        prefs.synchronize()
    }

    /// Dock 只在启动时读偏好，写完必须让它重启一次才会生效。
    private func restartDock() {
        if let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            kill(dock.processIdentifier, SIGTERM)
        }
    }

    // MARK: - 观测（判断 Dock 是否真被贴边唤出）

    /// 记录一条事件到探针日志（供排查用）。
    func logEvent(_ text: String) {
        appendProbe(text)
    }

    private var probeTimer: Timer?
    private var probeHits = 0

    private var probeLogURL: URL? {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/EdgeDock", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("dock-visibility.log")
    }

    /// 接管期间每 0.4 秒扫一次窗口列表：原生 Dock 一旦在屏幕上留下窗口就记一笔，
    /// 用于事后判断「贴边到底有没有把 Dock 拉出来」，不靠主观描述。
    private func startProbe() {
        guard probeTimer == nil else { return }
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.probeTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        probeTimer = timer
        // 起始标记：文件存在且只有起始行，就说明探针在跑、期间 Dock 未进屏。
        appendProbe("探针启动 " + DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .medium))
    }

    private func stopProbe() {
        probeTimer?.invalidate()
        probeTimer = nil
    }

    private func probeTick() {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        for info in list {
            // 中文本地化下 Dock 的 owner 是「程序坞」，不是 "Dock"；
            // 只匹配英文会一直漏记，日志里的「零记录」也就失去证明力。
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  owner == "Dock" || owner == "程序坞" else { continue }
            let bounds = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let onScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
            let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .medium)
            appendProbe("\(stamp) 原生 Dock 出现在屏幕 onScreen=\(onScreen) bounds=\(bounds)")
            break
        }
    }

    private func appendProbe(_ line: String) {
        guard let url = probeLogURL else { return }
        probeHits += 1
        // 命中过多时清空重来，避免日志无限增长。
        if probeHits > 200 {
            try? "（记录过多，已截断）".write(to: url, atomically: true, encoding: .utf8)
            probeHits = 0
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        if (try? handle.seekToEnd()) == nil {
            try? handle.truncate(atOffset: 0)
        }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        handle.write(data)
    }
}
