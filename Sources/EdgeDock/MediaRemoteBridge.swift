import Foundation
import CoreFoundation
import Darwin

/// 系统「正在播放」控制通道。
///
/// 绝大多数播放器（Apple Music、Spotify、VLC、IINA、网易云、QQ 音乐，
/// 以及 Electron 类第三方音乐应用）都会接入这套媒体中心。通过它发送
/// 命令不必逐家适配 AppleScript 脚本字典，也就不受白名单限制。
enum MediaRemoteBridge {

    /// MediaRemote 命令枚举中与控制相关的取值。
    /// 对应系统 MRMediaRemoteCommand：0=Play, 1=Pause, 2=TogglePlayPause,
    /// 3=Stop, 4=NextTrack, 5=PreviousTrack。toggle 若误用 3 会变成「停止」，
    /// 多数播放器（尤其 Electron 类）不响应，表现为点了没反应。
    enum Command: UInt32 {
        case play = 0
        case pause = 1
        case togglePlayPause = 2
        case stop = 3
        case nextTrack = 4
        case previousTrack = 5
    }

    private static let handle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
        RTLD_NOW
    )

    private typealias SendCommandFunction = @convention(c) (UInt32, CFDictionary?) -> Void

    private static let sendCommand: SendCommandFunction? = {
        guard let handle, let symbol = dlsym(handle, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(symbol, to: SendCommandFunction.self)
    }()

    static var isAvailable: Bool { sendCommand != nil }

    /// 向系统当前「正在播放」的 App 发送控制命令。
    @discardableResult
    static func send(_ command: Command) -> Bool {
        guard let sendCommand else { return false }
        sendCommand(command.rawValue, nil)
        return true
    }

    // MARK: - 正在播放信息

    /// 系统「正在播放」的一条快照：封面原图 + 曲名 + 是否播放中。
    struct NowPlayingSnapshot {
        let bundleID: String?
        let title: String?
        let artist: String?
        let artworkData: Data?
        let isPlaying: Bool
    }

    private typealias GetInfoFunction = @convention(c) (DispatchQueue, @escaping @convention(block) (CFDictionary?) -> Void) -> Void
    private typealias GetClientFunction = @convention(c) (DispatchQueue, @escaping @convention(block) (CFTypeRef?) -> Void) -> Void
    private typealias ClientBundleIDFunction = @convention(c) (CFTypeRef) -> Unmanaged<CFString>?

    private static let getInfo: GetInfoFunction? = {
        guard let handle, let s = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") else { return nil }
        return unsafeBitCast(s, to: GetInfoFunction.self)
    }()

    private static let getClient: GetClientFunction? = {
        guard let handle, let s = dlsym(handle, "MRMediaRemoteGetNowPlayingClient") else { return nil }
        return unsafeBitCast(s, to: GetClientFunction.self)
    }()

    private static let clientBundleID: ClientBundleIDFunction? = {
        guard let handle, let s = dlsym(handle, "MRNowPlayingClientGetBundleIdentifier") else { return nil }
        return unsafeBitCast(s, to: ClientBundleIDFunction.self)
    }()

    /// 同步读取当前「正在播放」信息。回调在全局队列执行，主线程等待不会死锁。
    /// 没有播放器在播、或超时，返回 nil。
    static func currentSnapshot(timeout: TimeInterval = 0.6) -> NowPlayingSnapshot? {
        guard let getInfo else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var info: [String: Any]?
        var clientID: String?

        let fetchInfo = {
            getInfo(DispatchQueue.global()) { dict in
                if let dict { info = dict as? [String: Any] }
                sem.signal()
            }
        }

        if let getClient, let clientBundleID {
            getClient(DispatchQueue.global()) { client in
                if let client, let bid = clientBundleID(client) {
                    clientID = bid.takeRetainedValue() as String
                }
                fetchInfo()
            }
        } else {
            fetchInfo()
        }

        guard sem.wait(timeout: .now() + timeout) == .success, let info else { return nil }

        var art: Data?
        for (key, value) in info where key.lowercased().contains("artwork") {
            if let data = value as? Data, data.count > 0 { art = data; break }
        }
        let rate = (info["playbackRate"] as? NSNumber)?.doubleValue ?? 0

        return NowPlayingSnapshot(
            bundleID: clientID,
            title: info["title"] as? String,
            artist: info["artist"] as? String,
            artworkData: art,
            isPlaying: rate > 0
        )
    }
}
