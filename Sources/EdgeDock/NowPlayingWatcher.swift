import Foundation
import AppKit

/// 系统「正在播放」的实时监听。
///
/// macOS 15.4+ 起 app 内进程读 MediaRemote 返回空（签名限制），因此用一个
/// Apple 平台签名的 /usr/bin/perl 加载适配器 dylib 来读；dylib 注册系统原生
/// 通知，切歌瞬间推送一行 JSON 到 stdout，本类解析后分发给订阅者。
///
/// 这是「第一时间响应切歌」的数据源，取代了原来每 30 秒才刷一次的 session.json。
final class NowPlayingWatcher {

    /// 一条正在播放快照。封面是媒体中心直接给出的原图，无需网络下载。
    struct Track {
        let title: String
        let artist: String
        let album: String
        let artworkData: Data?
        let pid: Int32?
        let isPlaying: Bool

        /// 曲目指纹：切歌即变。曲名+歌手+专辑足以区分；封面作为补充以防同名。
        var identifier: String {
            var id = "np|\(title)|\(artist)|\(album)"
            if let art = artworkData { id += "|\(art.count)" }
            return id
        }

        /// 展示给用户的曲名（曲名 - 歌手）。
        var displayTitle: String {
            let parts = [title, artist].filter { !$0.isEmpty }
            return parts.joined(separator: " - ")
        }
    }

    static let shared = NowPlayingWatcher()

    /// 订阅者：每次曲目快照更新（含首次、切歌、播放状态变化）都会收到。
    /// 用 token 注册，避免循环引用与集中管理订阅表。
    private var subscribers: [UUID: (Track) -> Void] = [:]
    private let subscribersLock = NSLock()

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    /// 跨 JSON 行的字节缓冲（一条封面 base64 可达数百 KB，会被拆成多次可读事件）。
    private var buffer = Data()
    /// 当前已知曲目，供新订阅者立即拿到初值。
    private var current: Track?
    private let currentLock = NSLock()

    /// 重启节流：进程意外退出时延迟重启，避免忙循环。
    private var restartWork: DispatchWorkItem?
    private var shouldRun = false

    private init() {}

    // MARK: - 生命周期

    func start() {
        shouldRun = true
        startProcess()
    }

    func stop() {
        shouldRun = false
        restartWork?.cancel()
        restartWork = nil
        terminateProcess()
    }

    private func startProcess() {
        guard shouldRun, process == nil else { return }
        guard let perl = Bundle.main.path(forResource: "now-playing", ofType: "pl"),
              let dylib = Bundle.main.path(forResource: "libnowplaying", ofType: "dylib") else {
            return
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [perl, dylib, "watch"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice

        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.shouldRun else { return }
                self.process = nil
                self.stdinPipe = nil
                self.stdoutPipe = nil
                self.buffer.removeAll()
                let work = DispatchWorkItem { [weak self] in self?.startProcess() }
                self.restartWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
            }
        }

        do {
            try p.run()
        } catch {
            return
        }
        self.process = p
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { return }
            self?.ingest(data)
        }
    }

    private func terminateProcess() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        // 关闭 stdin 写端 → perl 的 readabilityHandler 收到 EOF → 自行退出。
        try? stdinPipe?.fileHandleForWriting.close()
        process?.terminate()
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        buffer.removeAll()
    }

    // MARK: - 订阅

    /// 当前已知曲目快照（可能 nil）。供兜底逻辑判断是否已有权威的实时数据源。
    var currentTrack: Track? {
        currentLock.lock(); defer { currentLock.unlock() }
        return current
    }

    /// 注册订阅，返回 token。注册后会立即用当前已知曲目回调一次（若有）。
    @discardableResult
    func subscribe(_ handler: @escaping (Track) -> Void) -> UUID {
        let token = UUID()
        subscribersLock.lock()
        subscribers[token] = handler
        subscribersLock.unlock()
        if let current {
            handler(current)
        }
        return token
    }

    func unsubscribe(_ token: UUID) {
        subscribersLock.lock()
        subscribers.removeValue(forKey: token)
        subscribersLock.unlock()
    }

    // MARK: - 解析

    private func ingest(_ data: Data) {
        buffer.append(data)
        // 逐行切分：一行一条 JSON。用换行字节 0x0A 分隔。
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<newline])
            buffer.removeSubrange(buffer.startIndex...newline)
            parse(line)
        }
    }

    private func parse(_ line: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        if obj["error"] as? String != nil { return }
        if obj["empty"] as? Bool == true {
            // 没有播放器在播；保留最后已知曲目，不清空（浮层由自身显隐管理）。
            return
        }
        let title = obj["title"] as? String ?? ""
        let artist = obj["artist"] as? String ?? ""
        let album = obj["album"] as? String ?? ""
        let pid = (obj["pid"] as? NSNumber)?.int32Value
        let isPlaying = obj["isPlaying"] as? Bool ?? false
        var art: Data?
        if let b64 = obj["artwork"] as? String, !b64.isEmpty {
            art = Data(base64Encoded: b64)
        }
        let track = Track(title: title, artist: artist, album: album,
                          artworkData: art, pid: pid, isPlaying: isPlaying)

        currentLock.lock(); current = track; currentLock.unlock()

        subscribersLock.lock()
        let handlers = Array(subscribers.values)
        subscribersLock.unlock()
        DispatchQueue.main.async {
            for handler in handlers { handler(track) }
        }
    }
}
