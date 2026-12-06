import AppKit

/// 已知播放器清单及其 AppleScript 控制命令。
/// 同一能力按顺序尝试，兼容各家脚本字典的命名差异；
/// 命令发送失败（例如应用不支持）静默跳过，不打扰用户。
enum MediaPlayerCatalog {

    struct Commands {
        /// 依次尝试的「播放/暂停」命令
        let toggle: [String]
        /// 依次尝试的「下一首」命令
        let next: [String]
        /// 依次尝试的「上一首」命令
        let previous: [String]
    }

    /// Bundle ID -> 控制命令。新增播放器时在此登记即可。
    static let commands: [String: Commands] = [
        "com.apple.Music": Commands(
            toggle: ["playpause"],
            next: ["next track"],
            previous: ["previous track"]
        ),
        "com.spotify.client": Commands(
            toggle: ["playpause"],
            next: ["next track"],
            previous: ["previous track"]
        ),
        "com.netease.163music": Commands(
            toggle: ["playpause"],
            next: ["next track"],
            previous: ["previous track"]
        ),
        "com.tencent.qqmusic": Commands(
            toggle: ["playpause"],
            next: ["next track"],
            previous: ["previous track"]
        ),
        "org.videolan.vlc": Commands(
            toggle: ["playpause"],
            next: ["next"],
            previous: ["prev"]
        ),
        "com.colliderli.iina": Commands(
            toggle: ["playpause"],
            next: ["next"],
            previous: ["previous"]
        ),
        // QuickTime 只播单个文件，没有上下首；播放/暂停用条件句切换
        "com.apple.QuickTimePlayerX": Commands(
            toggle: ["if playing then pause else play"],
            next: [],
            previous: []
        ),
        "com.eltima.ElmediaPlayer": Commands(
            toggle: ["playpause", "if playing then pause else play"],
            next: ["next"],
            previous: ["prev"]
        ),
        "com.movist.movist": Commands(
            toggle: ["playpause", "if playing then pause else play"],
            next: ["next"],
            previous: ["previous"]
        ),
    ]

    /// 未登记播放器使用的通用脚本：多数媒体 App 支持其中至少一条标准命令。
    /// 全部失败时会再走系统媒体控制通道，不依赖脚本字典。
    static let fallbackCommands = Commands(
        toggle: ["playpause", "if playing then pause else play"],
        next: ["next track", "next"],
        previous: ["previous track", "previous", "back"]
    )

    /// 播放器特征词，用于识别白名单之外的新应用。
    /// 例如 MyGo Music 的标识是 dev.egoist.music，含 music 即可识别。
    private static let playerKeywords = [
        "music", "player", "spotify", "vlc", "iina", "netease",
        "qqmusic", "podcast", "audio", "radio", "sound", "youtube"
    ]

    /// 是否为播放器：优先查脚本白名单，再按标识与应用名特征识别。
    /// 是否打开由 DockItem 的运行状态决定。
    static func isPlayer(_ item: DockItem) -> Bool {
        guard item.kind == .app, let bundleID = item.bundleID else { return false }
        if commands[bundleID] != nil { return true }
        let text = "\(bundleID) \(item.name)".lowercased()
        return playerKeywords.contains { text.contains($0) }
    }

    /// 取某个播放器在某项控制上的候选脚本。
    static func scripts(for bundleID: String, command kind: MediaCommandKind) -> [String] {
        let set = commands[bundleID] ?? fallbackCommands
        switch kind {
        case .toggle: return set.toggle
        case .next: return set.next
        case .previous: return set.previous
        }
    }
}

/// 浮层上的三种控制动作。
enum MediaCommandKind: Equatable {
    case toggle, next, previous

    var mediaRemoteCommand: MediaRemoteBridge.Command {
        switch self {
        case .toggle: return .togglePlayPause
        case .next: return .nextTrack
        case .previous: return .previousTrack
        }
    }
}

/// 悬停播放器图标时弹出的控制浮层：上一首 / 播放暂停 / 下一首。
/// 与窗口缩略图不同，这里要接收鼠标事件，所以必须挡住 Dock 的悬停判定。
final class MediaControlsController {

    static let shared = MediaControlsController()

    private var panel: NSPanel?
    private var item: DockItem?
    /// 命中区：浮层本身 + 向 Dock 一侧延伸的一段，盖住图标与浮层之间的空隙。
    /// 鼠标从图标移向按钮时会穿过这段空隙，若不算进来浮层会被误判成「已离开」而收起。
    private var hitFrame: NSRect = .zero

    // 曲目刷新相关状态。浮层是长时间停留的，必须跟随播放器切歌更新封面与曲名，
    // 否则用户点「下一首」后看到的仍是上一首，直到移开鼠标再回来。
    private var currentView: MediaControlsView?
    private var pollBundleID: String?
    private var fallbackIcon: NSImage?
    private var currentIdentifier: String?
    /// 曲目已识别但封面尚未取到（下载超时/未完成）时置位，下一轮继续重试，
    /// 避免永久停在应用图标占位图上。
    private var coverPending = false

    /// 所有曲目读取串行化：确保「读快照→取图→更新」按发起顺序落地，
    /// 快的旧请求不会越过慢的新请求，从根本上消除结果乱序/被误丢弃的竞态。
    private let refreshQueue = DispatchQueue(label: "edu.ntvu.edgedock.media.refresh", qos: .userInitiated)
    /// Generation 只在主线程读写：hide 或切歌时自增，后台回调据此丢弃过期结果。
    private var generation: UInt64 = 0

    /// 文件监听：切歌时播放器改写 session.json，事件一到立即刷新（事件驱动）。
    /// 仅作为不接入系统媒体中心的播放器的兜底数据源。
    private var fileSource: DispatchSourceFileSystemObject?
    private var watchedFD: Int32 = -1
    /// 低频兜底轮询：网络等异常导致事件漏掉时，仍能最终同步（不作为主路径）。
    private var refreshTimer: Timer?
    /// NowPlayingWatcher 订阅 token：系统媒体中心的实时切歌事件（主路径）。
    private var watchToken: UUID?
    /// 当前图标对应的播放器 bundleID（来自 DockItem），用于匹配 watcher 快照。
    private var targetBundleID: String?

    private init() {}

    var isVisible: Bool { panel?.isVisible ?? false }

    /// 鼠标是否落在控制浮层内（屏幕坐标）。控制器据此判断
    /// 用户正要点按钮，Dock 不该在此期间收起或清掉悬停状态。
    func contains(_ point: NSPoint) -> Bool {
        guard panel != nil else { return false }
        return hitFrame.contains(point)
    }

    func show(for item: DockItem, anchor: NSRect, edge: Settings.Edge, container: NSRect) {
        hide()
        self.item = item
        let bundleID = item.bundleID ?? ""
        self.pollBundleID = bundleID
        self.targetBundleID = bundleID
        self.fallbackIcon = item.runningApp?.icon
        self.currentIdentifier = nil
        self.coverPending = false
        self.generation &+= 1

        // 先用应用图标即时显示浮层，封面在后台异步取。这样弹出不等待网络，
        // 也不会因同步读取封面而卡住 Dock 的悬停判定。
        let view = MediaControlsView(
            artwork: nil,
            fallbackIcon: self.fallbackIcon,
            onCommand: { [weak self] kind in
                guard let self, let item = self.item else { return }
                Self.send(kind, for: item)
                // 播放器切歌不是瞬时的：命令刚发出时读到的仍是旧曲目。
                // 连续补几次强制刷新覆盖切歌落地的时间窗口，靠指纹变化只会在
                // 真正切歌时更新一次，不会重复绘制。
                for delay in [0.15, 0.35, 0.7, 1.2] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.refresh(force: true)
                    }
                }
            }
        )
        self.currentView = view

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: view.preferredSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = NSColor.clear
        panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, NSWindow.CollectionBehavior.ignoresCycle]
        view.frame = NSRect(origin: .zero, size: view.preferredSize)
        panel.contentView = view

        var origin: NSPoint
        switch edge {
        case .left:
            origin = NSPoint(x: container.maxX + 10, y: anchor.midY - view.preferredSize.height / 2)
        case .right:
            origin = NSPoint(x: container.minX - view.preferredSize.width - 10, y: anchor.midY - view.preferredSize.height / 2)
        case .bottom:
            origin = NSPoint(x: anchor.midX - view.preferredSize.width / 2, y: container.maxY + 10)
        }

        if let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor.origin) }) {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - view.preferredSize.width - 8)
            origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - view.preferredSize.height - 8)
        }

        panel.setFrameOrigin(origin)
        panel.orderFront(nil)
        self.panel = panel

        // 命中区向 Dock 一侧多覆盖 24pt：包含图标与浮层之间约 10pt 的空隙，
        // 让鼠标能连续移过去点按钮，途中不被当成离开。
        let frame = panel.frame
        let bridge: CGFloat = 24
        switch edge {
        case .left:
            hitFrame = NSRect(x: frame.minX - bridge, y: frame.minY,
                              width: frame.width + bridge, height: frame.height)
        case .right:
            hitFrame = NSRect(x: frame.minX, y: frame.minY,
                              width: frame.width + bridge, height: frame.height)
        case .bottom:
            hitFrame = NSRect(x: frame.minX, y: frame.minY - bridge,
                              width: frame.width, height: frame.height + bridge)
        }

        // 主路径：订阅系统媒体中心的实时快照。切歌瞬间事件驱动地更新曲名与
        // 封面（封面内嵌在播放信息里，无需网络、无 30 秒文件延迟）。
        // 订阅会立即用当前已知曲目回调一次，故不必额外主动取一次。
        watchToken = NowPlayingWatcher.shared.subscribe { [weak self] track in
            self?.applyNowPlaying(track)
        }

        // 兜底路径：不接入系统媒体中心的播放器（如 watcher 无数据）仍读本地会话文件。
        refresh(force: true)
        startFileObserving(for: bundleID)
        ArtworkProvider.warmup(for: bundleID)

        // 极低频兜底：媒体中心通知与文件事件都漏掉时，最多 3s 仍能同步。
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refresh(force: false)
        }
    }

    /// 应用一条系统媒体中心快照。只有它属于当前图标对应的播放器时才更新，
    /// 避免在 A 图标上显示 B 播放器的曲目。封面是内嵌原图，直接可用。
    private func applyNowPlaying(_ track: NowPlayingWatcher.Track) {
        guard panel != nil, let view = currentView, matchesTarget(track) else { return }
        guard track.identifier != currentIdentifier else { return }
        currentIdentifier = track.identifier
        let image = track.artworkData.flatMap { NSImage(data: $0) } ?? fallbackIcon
        view.update(artwork: MediaControlsView.Artwork(image: image, title: track.displayTitle))
    }

    /// 快照是否属于当前图标对应的播放器。用 pid 反查 bundleID 精确匹配；
    /// pid 缺失时宽松接受（总比不显示强）。
    private func matchesTarget(_ track: NowPlayingWatcher.Track) -> Bool {
        guard let target = targetBundleID else { return false }
        guard let pid = track.pid else { return true }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid }),
              let bid = app.bundleIdentifier else { return true }
        return bid == target
    }

    /// 监听播放器状态文件所在目录。切歌时 Electron 播放器改写 session.json，
    /// 目录的写入/创建事件经 DispatchSource 立即送到，比任何轮询都快；
    /// 监听目录（而非单文件 fd）可兼容「写临时文件再原子替换」的更新方式。
    private func startFileObserving(for bundleID: String) {
        guard let dir = ArtworkProvider.observedDirectory(for: bundleID) else { return }
        let fd = open(dir.path, O_RDONLY)
        guard fd >= 0 else { return }
        watchedFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete, .attrib],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            // 目录里 settings.json 等也会变动；refresh 内部按指纹去重，
            // 无变化时不重绘，故无需在此额外过滤文件名。
            self?.refresh(force: false)
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        fileSource = source
    }

    /// 读取当前曲目，变化时热更新浮层的封面与曲名。
    /// - force: 控制命令后主动调用，即使指纹未变也重试（例如封面首帧尚未下载完成）。
    ///
    /// 两条通道严格分离，杜绝互相拖累：
    /// - 快通道：读快照（微秒级）+ 查缓存，立即回主线程更新曲名与已缓存封面；
    ///   这条链路上没有任何网络等待，所以曲名永远第一时间响应切歌。
    /// - 慢通道：只有缓存未命中时才发起独立下载任务，完成后再补一次封面。
    ///   下载绝不占用快通道的串行队列，也不会阻塞曲名刷新。
    /// generation 在主线程自增，hide 或切歌后旧的在途回调一律丢弃。
    private func refresh(force: Bool) {
        guard let bundleID = pollBundleID, panel != nil else { return }
        // 若系统媒体中心已有本播放器的实时曲目，由 watcher 分支全权更新，
        // 绝不能再读滞后的 session.json 覆盖掉刚推送的新曲名/封面。
        if let np = NowPlayingWatcher.shared.currentTrack, matchesTarget(np) {
            return
        }
        let gen = generation
        refreshQueue.async { [weak self] in
            guard let self else { return }
            // 快通道：快照读取（微秒级），不含任何网络。
            guard let snapshot = ArtworkProvider.snapshot(for: bundleID) else { return }
            let cached = ArtworkProvider.cachedImage(for: snapshot)

            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel != nil, self.generation == gen,
                      let view = self.currentView else { return }

                let isFirstLoad = self.currentIdentifier == nil
                let changed = snapshot.identifier != self.currentIdentifier
                // 只有真正需要处理的结果才更新，避免每次文件写入事件都重绘。
                guard force || isFirstLoad || changed || self.coverPending else { return }
                self.currentIdentifier = snapshot.identifier
                let needsDownload = cached == nil && snapshot.artworkURL != nil
                self.coverPending = needsDownload
                // 曲名 + 缓存封面立即更新，不等下载。
                view.update(artwork: MediaControlsView.Artwork(
                    image: cached ?? self.fallbackIcon,
                    title: snapshot.title
                ))

                // 慢通道：缓存未命中，另起独立任务下载，完成后只补封面。
                if needsDownload {
                    self.downloadCover(for: snapshot, gen: gen)
                }
            }
        }
    }

    /// 独立下载封面，不占用快通道队列。下载期间若发生切歌（identifier 变化）
    /// 或浮层关闭（generation 变化），结果自动作废，不会把旧封面覆盖到新曲上。
    private func downloadCover(for snapshot: ArtworkProvider.Snapshot, gen: UInt64) {
        let identifier = snapshot.identifier
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let image = ArtworkProvider.image(for: snapshot) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel != nil, self.generation == gen,
                      self.currentIdentifier == identifier,
                      let view = self.currentView else { return }
                self.coverPending = false
                view.update(artwork: MediaControlsView.Artwork(
                    image: image,
                    title: snapshot.title
                ))
            }
        }
    }

    func hide() {
        if let watchToken {
            NowPlayingWatcher.shared.unsubscribe(watchToken)
            self.watchToken = nil
        }
        refreshTimer?.invalidate()
        refreshTimer = nil
        fileSource?.cancel()
        fileSource = nil
        if watchedFD >= 0 {
            // fd 由 source 的 cancelHandler 关闭，这里只复位记录。
            watchedFD = -1
        }
        generation &+= 1
        currentIdentifier = nil
        coverPending = false
        pollBundleID = nil
        targetBundleID = nil
        currentView = nil
        fallbackIcon = nil
        panel?.orderOut(nil)
        panel = nil
        item = nil
        hitFrame = .zero
    }

    /// 控制播放器。
    /// - 播放/暂停：优先走系统媒体通道（命令码 2 = TogglePlayPause）。
    ///   Electron 类应用的 AppleScript「playpause」常执行成功却无效果，
    ///   只有系统媒体键能可靠切换；白名单里脚本字典可靠的播放器仍可用脚本。
    /// - 上一首/下一首：先试脚本，失败再走系统媒体通道。
    private static func send(_ kind: MediaCommandKind, for item: DockItem) {
        let bundleID = item.bundleID ?? ""
        let app = item.runningApp
        let isKnownPlayer = MediaPlayerCatalog.commands[bundleID] != nil

        DispatchQueue.global(qos: .userInitiated).async {
            var handled = false

            // toggle 对未登记播放器直接走媒体通道；已登记播放器先试脚本。
            let tryScript = !(kind == .toggle && !isKnownPlayer)
            if tryScript {
                let scripts = MediaPlayerCatalog.scripts(for: bundleID, command: kind)
                for command in scripts {
                    let source = "tell application id \"\(bundleID)\" to \(command)"
                    guard let script = NSAppleScript(source: source) else { continue }
                    var error: NSDictionary?
                    script.executeAndReturnError(&error)
                    if error == nil {
                        handled = true
                        break
                    }
                }
            }
            guard !handled else { return }

            // 脚本字典不可用或不适用：激活目标应用，再让系统媒体控制作用于它。
            if let app {
                DispatchQueue.main.async { app.activate(options: [.activateIgnoringOtherApps]) }
            }
            Thread.sleep(forTimeInterval: 0.18)
            MediaRemoteBridge.send(kind.mediaRemoteCommand)
        }
    }
}

/// 控制浮层内容：深色圆角底，上排专辑封面，下排三个等宽按钮。
private final class MediaControlsView: NSView {

    typealias CommandKind = MediaCommandKind

    /// 专辑封面（没有封面时用应用图标兜底）。
    struct Artwork {
        let image: NSImage?
        let title: String?
    }

    private let panelWidth: CGFloat = 160
    private let coverSide: CGFloat = 136      // 封面正方形边长
    private let topPadding: CGFloat = 12
    private let coverToButtons: CGFloat = 10
    private let buttonSize: CGFloat = 36
    private let buttonGap: CGFloat = 8
    private let bottomPadding: CGFloat = 12

    private let onCommand: (CommandKind) -> Void
    private var artwork: Artwork?
    private let fallbackIcon: NSImage?

    /// 曲目切换时热更新封面与曲名，不重建整个浮层（避免闪烁与命中区跳动）。
    func update(artwork: Artwork) {
        self.artwork = artwork
        coverView.art = artwork.image
        needsDisplay = true
    }

    /// 封面视图：只负责绘制，不接收事件。
    private final class CoverView: NSView {
        var art: NSImage?
        var placeholder: NSImage?
        // 保持默认（左下原点）：NSImage.draw(in:) 按此坐标系绘制，
        // 若设为 true 封面会上下颠倒（封面文字镜像反转）。
        override var isFlipped: Bool { false }
        override func draw(_ dirtyRect: NSRect) {
            let image = art ?? placeholder
            guard let image else { return }
            let rect = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
            rect.addClip()
            drawFilling(image, in: bounds)
        }
        private func drawFilling(_ image: NSImage, in rect: NSRect) {
            let s = image.size
            guard s.width > 0, s.height > 0 else { return }
            let scale = max(rect.width / s.width, rect.height / s.height)
            let drawn = NSSize(width: s.width * scale, height: s.height * scale)
            image.draw(
                in: NSRect(
                    x: rect.midX - drawn.width / 2,
                    y: rect.midY - drawn.height / 2,
                    width: drawn.width,
                    height: drawn.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
        }
    }

    private let coverView = CoverView()
    private lazy var previousButton: NSButton = Self.makeButton(
        symbol: "backward.end.fill",
        accessibility: "上一首"
    )
    private lazy var toggleButton: NSButton = Self.makeButton(
        symbol: "playpause.fill",
        accessibility: "播放或暂停"
    )
    private lazy var nextButton: NSButton = Self.makeButton(
        symbol: "forward.end.fill",
        accessibility: "下一首"
    )

    init(artwork: Artwork?, fallbackIcon: NSImage?, onCommand: @escaping (CommandKind) -> Void) {
        self.artwork = artwork
        self.fallbackIcon = fallbackIcon
        self.onCommand = onCommand
        super.init(frame: .zero)
        coverView.art = artwork?.image
        coverView.placeholder = fallbackIcon
        addSubview(coverView)
        addSubview(previousButton)
        addSubview(toggleButton)
        addSubview(nextButton)
        previousButton.target = self
        previousButton.action = #selector(previousPressed)
        toggleButton.target = self
        toggleButton.action = #selector(togglePressed)
        nextButton.target = self
        nextButton.action = #selector(nextPressed)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var preferredSize: NSSize {
        NSSize(width: panelWidth, height: topPadding + coverSide + coverToButtons + buttonSize + bottomPadding)
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let coverRect = NSRect(
            x: (bounds.width - coverSide) / 2,
            y: topPadding,
            width: coverSide,
            height: coverSide
        )
        coverView.frame = coverRect

        let buttonY = topPadding + coverSide + coverToButtons
        let slots: [NSButton] = [previousButton, toggleButton, nextButton]
        let totalWidth = CGFloat(slots.count) * buttonSize + CGFloat(slots.count - 1) * buttonGap
        let startX = (bounds.width - totalWidth) / 2
        for (index, button) in slots.enumerated() {
            button.frame = NSRect(
                x: startX + CGFloat(index) * (buttonSize + buttonGap),
                y: buttonY,
                width: buttonSize,
                height: buttonSize
            )
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let background = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        NSColor.black.withAlphaComponent(0.78).setFill()
        background.fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        background.lineWidth = 1
        background.stroke()

        // 封面细边框
        let coverRect = NSRect(
            x: (bounds.width - coverSide) / 2,
            y: topPadding,
            width: coverSide,
            height: coverSide
        )
        NSColor.white.withAlphaComponent(0.12).setStroke()
        let border = NSBezierPath(roundedRect: coverRect, xRadius: 8, yRadius: 8)
        border.lineWidth = 1
        border.stroke()

        // 曲名（有封面时才画，避免挤压按钮）
        if let title = artwork?.title, !title.isEmpty {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.9),
                .paragraphStyle: paragraph
            ]
            let titleRect = NSRect(
                x: 8,
                y: topPadding + coverSide + 1,
                width: bounds.width - 16,
                height: 13
            )
            (title as NSString).draw(in: titleRect, withAttributes: attrs)
        }
    }

    // MARK: - 按钮动作

    @objc private func previousPressed() { onCommand(.previous) }
    @objc private func togglePressed() { onCommand(.toggle) }
    @objc private func nextPressed() { onCommand(.next) }

    /// 图片按钮：无边框、白色图标；target/action 在初始化后按槽位挂接。
    private static func makeButton(
        symbol: String,
        accessibility: String
    ) -> NSButton {
        let button = NSButton(
            image: NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility) ?? NSImage(),
            target: nil,
            action: nil
        )
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.contentTintColor = NSColor.white
        button.alignment = .center
        button.setButtonType(.momentaryChange)
        button.toolTip = accessibility
        return button
    }
}
