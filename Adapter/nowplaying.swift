// MediaRemote 适配器：由 Apple 平台签名的 /usr/bin/perl 通过 DynaLoader 加载。
// macOS 15.4+ 起，app 内进程读 MRMediaRemoteGetNowPlayingInfo 返回空（签名限制），
// 平台二进制 perl 仍能读到。本库导出两个 C 符号供 perl 调用：
//   edgedock_np_get()   —— 读一次正在播放信息，打印一行 JSON 后返回；
//   edgedock_np_watch() —— 注册系统原生通知，切歌/播放状态变化时打印一行 JSON，常驻。
//
// 输出 JSON 字段：title, artist, album, artwork(Base64), bundleID, isPlaying。
// 用 stdout 逐行输出、stdin 关闭即退出，供 app 端以进程间通信方式消费。

import Foundation
import Darwin

private typealias InfoCallback = @convention(block) (NSDictionary?) -> Void
private typealias InfoFunction = @convention(c) (DispatchQueue, @escaping InfoCallback) -> Void
private typealias PIDCallback = @convention(block) (Int32) -> Void
private typealias PIDFunction = @convention(c) (DispatchQueue, @escaping PIDCallback) -> Void
private typealias RegisterFunction = @convention(c) (DispatchQueue) -> Void

private let mrPath = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"

private func function<T>(_ handle: UnsafeMutableRawPointer?, _ name: String, as: T.Type) -> T? {
    guard let handle, let symbol = dlsym(handle, name) else { return nil }
    return unsafeBitCast(symbol, to: T.self)
}

/// 打印恰好一行 JSON 并立即刷出（stdout 需 unbuffered）。
private func emit(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
          var line = String(data: data, encoding: .utf8) else { return }
    line += "\n"
    FileHandle.standardOutput.write(Data(line.utf8))
}

/// 读一次系统「正在播放」，组装成 JSON 输出。
private func readAndEmit() {
    guard let handle = dlopen(mrPath, RTLD_LAZY) else {
        emit(["error": "dlopen failed"])
        return
    }
    guard let getInfo = function(handle, "MRMediaRemoteGetNowPlayingInfo", as: InfoFunction.self) else {
        emit(["error": "no getInfo"])
        return
    }

    let sem = DispatchSemaphore(value: 0)
    var info: NSDictionary?
    getInfo(DispatchQueue.global()) { info = $0; sem.signal() }
    guard sem.wait(timeout: .now() + 2) == .success, let info else {
        emit(["empty": true])   // 没有播放器在播
        return
    }

    var reply: [String: Any] = [:]
    reply["title"] = info["kMRMediaRemoteNowPlayingInfoTitle"] as? String ?? ""
    reply["artist"] = info["kMRMediaRemoteNowPlayingInfoArtist"] as? String ?? ""
    reply["album"] = info["kMRMediaRemoteNowPlayingInfoAlbum"] as? String ?? ""
    if let art = info["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data, !art.isEmpty {
        reply["artwork"] = art.base64EncodedString()
    }
    let rate = (info["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? NSNumber)?.doubleValue ?? 0
    reply["isPlaying"] = rate > 0

    // 输出正在播放应用的 PID，由 app 端（正常 AppKit 环境）反查 bundleID。
    // 在 perl 宿主里初始化 AppKit 会崩溃，故此处绝不碰 NSWorkspace。
    if let getPID = function(handle, "MRMediaRemoteGetNowPlayingApplicationPID", as: PIDFunction.self) {
        let pidSem = DispatchSemaphore(value: 0)
        var pid: Int32 = -1
        getPID(DispatchQueue.global()) { pid = $0; pidSem.signal() }
        if pidSem.wait(timeout: .now() + 1) == .success, pid > 0 {
            reply["pid"] = pid
        }
    }

    emit(reply)
}

/// 一次性读取：读一行即返回。
@_cdecl("edgedock_np_get")
public func edgedockNPGet() {
    readAndEmit()
}

/// 常驻监听：注册系统原生通知，切歌瞬间读取并输出。stdin 关闭时退出。
@_cdecl("edgedock_np_watch")
public func edgedockNPWatch() {
    guard let handle = dlopen(mrPath, RTLD_LAZY),
          let register = function(handle, "MRMediaRemoteRegisterForNowPlayingNotifications", as: RegisterFunction.self) else {
        emit(["error": "notifications unavailable"])
        return
    }
    register(.main)

    let names = [
        "kMRMediaRemoteNowPlayingInfoDidChangeNotification",
        "kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
        "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
        "kMRMediaRemotePlayerNowPlayingInfoDidChangeNotification",
        "kMRMediaRemotePlayerNowPlayingStateDidChange",
        "kMRMediaRemoteNowPlayingApplicationClientStateDidChange",
    ]
    let reader = DispatchQueue(label: "edu.ntvu.edgedock.np.reader")
    var pending: DispatchWorkItem?
    // 0.12s 防抖：切歌常伴随多条通知连发，合并成一次读取，避免抖动与重复绘制。
    func scheduleRead() {
        pending?.cancel()
        let work = DispatchWorkItem { readAndEmit() }
        pending = work
        reader.asyncAfter(deadline: .now() + 0.12, execute: work)
    }
    let observers = names.map { name in
        NotificationCenter.default.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
            scheduleRead()
        }
    }

    readAndEmit()   // 启动即刻输出当前状态（先输出，再挂 stdin 监听）

    // stdin 收到 EOF（app 退出关闭管道）即结束常驻进程。
    FileHandle.standardInput.readabilityHandler = { handle in
        if handle.availableData.isEmpty { exit(0) }
    }

    withExtendedLifetime(observers) { RunLoop.main.run() }
}
