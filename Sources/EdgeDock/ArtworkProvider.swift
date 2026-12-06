import AppKit
import Foundation

/// 当前播放曲目的封面来源。
///
/// 不同播放器的封面存放方式差别很大：
/// 1. Apple Music / Spotify / VLC 等接入了系统「正在播放」中心的，直接读 MediaRemote；
/// 2. MyGo Music（网易云系 Electron 客户端）不注册媒体中心，但会把播放队列实时写进
///    `~/Library/Application Support/MyGo Music/session.json`，其中带每首歌的封面 URL，
///    据此下载封面。
///
/// 读取分为两步，便于做到「第一时间」响应切歌：
/// - `snapshot(for:)` 只读元数据，微秒级，含一个 `identifier` 曲目指纹；
/// - `image(for:)` 才取封面，命中缓存立即返回，否则下载。
/// 切歌检测只看指纹，不必每次等网络，也不会因下载阻塞而错过切歌时机。
enum ArtworkProvider {

    /// 当前曲目快照。读取极快，不含任何网络请求。
    struct Snapshot {
        /// 曲目指纹（曲名 / 队列索引 / 封面 URL 的组合）。切歌即变，用于检测刷新时机。
        let identifier: String
        let title: String?
        /// MyGo：需要从网络下载的封面 URL。
        let artworkURL: String?
        /// 系统媒体中心：已经内嵌在播放信息里的封面。
        let artworkImage: NSImage?
    }

    /// 该播放器的状态文件所在目录，供 `DispatchSource` 监听。
    /// 监听目录而非单个文件：Electron 应用可能用「写临时文件再原子替换」的方式
    /// 更新 session.json，此时文件 fd 会失效，而目录事件始终有效。
    /// 非文件型播放器返回 nil。
    static func observedDirectory(for bundleID: String) -> URL? {
        switch bundleID {
        case "dev.egoist.music":
            return URL(fileURLWithPath: NSHomeDirectory()
                + "/Library/Application Support/MyGo Music")
        default:
            return nil
        }
    }

    /// 同步读取当前曲目快照（微秒级，无网络）。
    static func snapshot(for bundleID: String) -> Snapshot? {
        // 1. 有本地会话适配的播放器优先读本地，绕开 MediaRemote 的 0.6s 无效等待。
        if bundleID == "dev.egoist.music", let s = myGoSnapshot() { return s }

        // 2. 系统媒体中心（Apple Music / Spotify 等）
        if let now = MediaRemoteBridge.currentSnapshot(),
           now.bundleID == bundleID || now.bundleID == nil {
            let identifier = "mr|\(now.bundleID ?? "")|\(now.title ?? "")|\(now.artist ?? "")"
            return Snapshot(
                identifier: identifier,
                title: now.title ?? now.artist,
                artworkURL: nil,
                artworkImage: now.artworkData.flatMap { NSImage(data: $0) }
            )
        }
        return nil
    }

    /// 只查内存缓存，绝不下载。曲名更新走这条快通道，不会因为等网络被拖慢。
    static func cachedImage(for snapshot: Snapshot) -> NSImage? {
        if let image = snapshot.artworkImage { return image }
        guard let url = snapshot.artworkURL else { return nil }
        let normalized = normalize(url)
        cacheLock.lock()
        let image = cache[normalized]
        cacheLock.unlock()
        return image
    }

    /// 取快照对应的封面，缓存未命中时同步下载。仅供独立的后台下载任务调用，
    /// 绝不能放在读取/更新队列里，否则下载等待会堵住曲名刷新。
    static func image(for snapshot: Snapshot) -> NSImage? {
        if let image = snapshot.artworkImage { return image }
        guard let url = snapshot.artworkURL else { return nil }
        return loadImage(urlString: url)
    }

    /// 后台预热当前队列里所有曲目的封面。用户切歌时封面已在缓存，
    /// 事件一到即可零延迟显示——这是消除「切歌后封面滞后」的关键。
    /// 只预热一次（进程内），带宽开销约几 MB，循环在低优先级队列进行。
    static func warmup(for bundleID: String) {
        guard bundleID == "dev.egoist.music" else { return }
        guard !warmupDone else { return }
        warmupDone = true
        let path = NSHomeDirectory() + "/Library/Application Support/MyGo Music/session.json"
        DispatchQueue.global(qos: .utility).async {
            guard let data = FileManager.default.contents(atPath: path),
                  let session = try? JSONDecoder().decode(MyGoSession.self, from: data),
                  let queue = session.queue else { return }
            for track in queue {
                guard let url = track.album?.imageUrl else { continue }
                _ = loadImage(urlString: url)
            }
        }
    }

    private static var warmupDone = false

    // MARK: - MyGo Music（网易云系 Electron 客户端）

    private struct MyGoSession: Decodable {
        struct Track: Decodable {
            struct Album: Decodable {
                let imageUrl: String?
            }
            struct Artist: Decodable {
                let name: String?
            }
            let name: String?
            let artists: [Artist]?
            let album: Album?
        }
        let queue: [Track]?
        let order: [Int]?
        let at: Int?
    }

    private static func myGoSnapshot() -> Snapshot? {
        let path = NSHomeDirectory() + "/Library/Application Support/MyGo Music/session.json"
        guard let data = FileManager.default.contents(atPath: path),
              let session = try? JSONDecoder().decode(MyGoSession.self, from: data),
              let queue = session.queue,
              let at = session.at else { return nil }

        // order[at] 才是 queue 中的真实下标；没有 order 时退化为 at
        let index: Int
        if let order = session.order, at >= 0, at < order.count {
            index = order[at]
        } else {
            index = at
        }
        guard index >= 0, index < queue.count else { return nil }

        let track = queue[index]
        let urlString = track.album?.imageUrl
        // 指纹纳入 at、索引、曲名与封面 URL：切歌、切队列顺序都能识别出来。
        let identifier = "mygo|\(at)|\(index)|\(track.name ?? "")|\(urlString ?? "")"
        let artist = track.artists?.compactMap { $0.name }.joined(separator: "、") ?? ""
        let parts = [track.name ?? "", artist].filter { !$0.isEmpty }
        let title = parts.isEmpty ? nil : parts.joined(separator: " - ")
        return Snapshot(
            identifier: identifier,
            title: title,
            artworkURL: urlString,
            artworkImage: nil
        )
    }

    // MARK: - 封面下载与缓存

    /// 命中过的封面缓存：`imageUrl -> 图片`。曲库封面 URL 稳定，缓存价值高。
    private static var cache: [String: NSImage] = [:]
    private static let cacheLock = NSLock()

    /// 封面 URL 归一化：`param=...` 统一换成 300×300，作为缓存键。
    private static func normalize(_ urlString: String) -> String {
        if let range = urlString.range(of: "?param=") {
            return String(urlString[..<range.lowerBound]) + "?param=300y300"
        }
        return urlString
    }

    /// 下载封面：命中缓存直接返回，否则同步下载（调用方须在后台队列）。
    private static func loadImage(urlString: String) -> NSImage? {
        let normalized = normalize(urlString)

        cacheLock.lock()
        let cached = cache[normalized]
        cacheLock.unlock()
        if let cached { return cached }

        guard let url = URL(string: normalized) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 1.5)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")

        let sem = DispatchSemaphore(value: 0)
        var image: NSImage?
        URLSession.shared.dataTask(with: request) { data, _, _ in
            if let data, let img = NSImage(data: data) { image = img }
            sem.signal()
        }.resume()
        guard sem.wait(timeout: .now() + 2.0) == .success, let image else { return nil }

        cacheLock.lock()
        cache[normalized] = image
        cacheLock.unlock()
        return image
    }
}
