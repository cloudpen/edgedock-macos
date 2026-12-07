import AppKit

/// 可成为 key window 的面板：borderless + nonactivatingPanel 组合默认
/// canBecomeKeyWindow 为 false，导致内部检索框永远收不到键盘输入。
fileprivate final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// 网格面板里的一项内容。
struct GridEntry {
    let name: String
    let icon: NSImage
    let url: URL
}

/// 文件夹内容的图标网格：7 列，大图标在上、名称在下，点击回调。
final class IconGridView: NSView {

    static let columns = 7
    static let cellWidth: CGFloat = 126
    static let cellHeight: CGFloat = 118
    static let iconSize: CGFloat = 72

    var entries: [GridEntry] = [] {
        didSet {
            hoveredIndex = nil
            needsDisplay = true
        }
    }

    var emptyMessage: String = "没有内容" {
        didSet { needsDisplay = true }
    }

    var onOpen: ((URL) -> Void)?
    /// 右键某项，回传索引与事件（供弹出上下文菜单）。
    var onRightClick: ((Int, NSEvent) -> Void)?

    override var isFlipped: Bool { true }

    private var hoveredIndex: Int?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        ))
    }

    private func cellRect(at index: Int) -> CGRect {
        let column = index % Self.columns
        let row = index / Self.columns
        return CGRect(
            x: CGFloat(column) * Self.cellWidth,
            y: CGFloat(row) * Self.cellHeight,
            width: Self.cellWidth,
            height: Self.cellHeight
        )
    }

    private func index(at point: NSPoint) -> Int? {
        guard !entries.isEmpty else { return nil }
        for index in entries.indices where cellRect(at: index).contains(point) {
            return index
        }
        return nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !entries.isEmpty else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byWordWrapping
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph
            ]
            let textRect = CGRect(
                x: 40,
                y: bounds.midY - 30,
                width: bounds.width - 80,
                height: 60
            )
            (emptyMessage as NSString).draw(in: textRect, withAttributes: attributes)
            return
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingMiddle
        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(0.85),
            .paragraphStyle: paragraph
        ]

        for (index, entry) in entries.enumerated() {
            let cell = cellRect(at: index)

            if hoveredIndex == index {
                let highlight = NSBezierPath(
                    roundedRect: cell.insetBy(dx: 5, dy: 5),
                    xRadius: 12,
                    yRadius: 12
                )
                NSColor.labelColor.withAlphaComponent(0.07).setFill()
                highlight.fill()
            }

            let size = Self.iconSize
            let iconRect = CGRect(
                x: cell.midX - size / 2,
                y: cell.minY + 10,
                width: size,
                height: size
            )
            entry.icon.draw(in: iconRect)

            let labelRect = CGRect(
                x: cell.minX + 6,
                y: cell.minY + 10 + size + 8,
                width: cell.width - 12,
                height: 16
            )
            (entry.name as NSString).draw(in: labelRect, withAttributes: labelAttributes)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let newIndex = index(at: point)
        if newIndex != hoveredIndex {
            hoveredIndex = newIndex
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoveredIndex = nil
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = index(at: point), index < entries.count else { return }
        onOpen?(entries[index].url)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = index(at: point), index < entries.count else { return }
        onRightClick?(index, event)
    }
}

/// 文件夹堆叠面板：贴边弹出，白色圆角大面板，顶部居中标题，网格浏览。
/// 视觉参照系统 Dock 的文件夹堆叠窗口。
/// 检索框文本变化转发（NSObject 协议要求，故独立成类）。
private final class SearchFieldDelegate: NSObject, NSTextFieldDelegate {
    var onChange: ((String) -> Void)?
    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        onChange?(field.stringValue)
    }
}

final class IconGridPanel {

    fileprivate let panel: KeyablePanel
    private let effectView: NSVisualEffectView
    private let scrollView: NSScrollView
    private let gridView: IconGridView
    private let titleLabel: NSTextField
    /// 检索框容器：自绘浅色圆角底 + 左侧放大镜 + 输入框，位置可控。
    private let searchBox: NSView
    private let searchIcon: NSImageView
    private let searchInput: NSTextField
    private let searchDelegate = SearchFieldDelegate()
    private var outsideMonitor: Any?

    private let sidePadding: CGFloat = 30
    private let plainHeaderHeight: CGFloat = 52
    private let bottomPadding: CGFloat = 22
    private let maxVisibleRows = 5

    private var currentTitle: String?
    private var currentShowsSearch = false
    /// 检索框文本变化回调，仅应用面板使用。
    var onSearchTextChanged: ((String) -> Void)?

    /// 有检索框时顶部需要额外空间；文件夹内因多了返回标题，再多留一行。
    private var headerHeight: CGFloat {
        guard currentShowsSearch else { return plainHeaderHeight }
        return currentTitle == nil ? 62 : 92
    }

    private(set) var isVisible = false

    init() {
        let contentWidth = IconGridView.cellWidth * CGFloat(IconGridView.columns)
        let width = contentWidth + sidePadding * 2
        let height = plainHeaderHeight + CGFloat(maxVisibleRows) * IconGridView.cellHeight + bottomPadding

        panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        // 检索面板必须真正成为 key window 才能收键盘，不能"仅在需要时"成为 key。
        panel.becomesKeyOnlyIfNeeded = false
        panel.animationBehavior = .none

        effectView = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 20
        effectView.layer?.masksToBounds = true
        effectView.autoresizingMask = [.width, .height]
        panel.contentView = effectView

        // 面板与背后窗口同为浅色时容易糊在一起，加一条极淡的描边区分层次
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor

        gridView = IconGridView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: IconGridView.cellHeight))
        gridView.wantsLayer = true

        scrollView = NSScrollView(frame: NSRect(
            x: sidePadding,
            y: bottomPadding,
            width: contentWidth,
            height: CGFloat(maxVisibleRows) * IconGridView.cellHeight
        ))
        scrollView.drawsBackground = false
        // 系统堆叠窗口不显示滚动条，内容超出时可继续用滚轮/触控板滚动
        scrollView.hasVerticalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.horizontalScrollElasticity = .none
        scrollView.documentView = gridView
        effectView.addSubview(scrollView)

        titleLabel = NSTextField(labelWithString: "")
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center
        titleLabel.isSelectable = false
        effectView.addSubview(titleLabel)

        // 自绘检索框：容器画圆角浅底，放大镜固定在左侧，输入框从放大镜右侧开始。
        // 不用无边框 NSSearchField——其内置放大镜图标与文字在 macOS 上会错位。
        let boxHeight: CGFloat = 30
        searchBox = NSView(frame: NSRect(x: 0, y: 0, width: contentWidth - 16, height: boxHeight))
        searchBox.wantsLayer = true
        // 动态中性灰：跟随系统深浅模式，白天是淡墨、黑夜是微光，与 popover 毛玻璃同调，
        // 避免 controlBackgroundColor 在白天模式下发灰发脏、与面板色调割裂。
        searchBox.layer?.backgroundColor = Self.searchBoxColor().cgColor
        searchBox.layer?.cornerRadius = 8
        searchBox.isHidden = true

        let iconSide: CGFloat = 15
        // 离屏像素实测：NSTextField 的 placeholder 文字渲染偏上，按 frame 几何居中会
        // 让图标与文字都挤在框上半部。inputY=-1、iconY=8 时两者视觉中心都落在框中心。
        searchIcon = NSImageView(frame: NSRect(x: 9, y: 8,
                                               width: iconSide, height: iconSide))
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        searchIcon.contentTintColor = .secondaryLabelColor
        searchIcon.imageScaling = .scaleProportionallyUpOrDown
        searchIcon.isEditable = false
        searchBox.addSubview(searchIcon)

        searchInput = NSTextField(frame: NSRect(x: 30, y: -1,
                                                width: contentWidth - 16 - 38, height: 24))
        searchInput.placeholderString = "检索应用"
        searchInput.font = NSFont.systemFont(ofSize: 13)
        searchInput.isBordered = false
        searchInput.drawsBackground = false
        searchInput.focusRingType = .none
        searchInput.delegate = searchDelegate
        searchBox.addSubview(searchInput)

        effectView.addSubview(searchBox)

        gridView.onOpen = { [weak self] url in
            guard let self else { return }
            if let handler = self.onItemOpen {
                handler(url)
            } else {
                NSWorkspace.shared.open(url)
                self.hide()
            }
        }

        searchDelegate.onChange = { [weak self] text in
            self?.onSearchTextChanged?(text)
        }

        let titleClick = NSClickGestureRecognizer(target: self, action: #selector(titleClicked))
        titleLabel.addGestureRecognizer(titleClick)
    }

    /// 检索框底色：动态适配深浅模式，与 popover 毛玻璃同调。
    /// 白天用极低透明度的黑（淡墨凹陷感），黑夜用极低透明度的白（微光凸起感），
    /// 比 controlBackgroundColor 更干净，不会在浅色下发灰发脏。
    private static func searchBoxColor() -> NSColor {
        NSColor(name: nil, dynamicProvider: { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return dark
                ? NSColor.white.withAlphaComponent(0.10)
                : NSColor.black.withAlphaComponent(0.055)
        })
    }

    var frame: NSRect { panel.frame }

    /// 弹出上下文菜单用的宿主视图。
    var hostView: NSView { effectView }

    /// 供应用面板接管右键菜单：设置网格项右键回调。
    var onItemRightClick: ((Int, NSEvent) -> Void)? {
        get { gridView.onRightClick }
        set { gridView.onRightClick = newValue }
    }

    /// 网格项点击回调。默认用 Finder 打开 URL；应用面板接管为「进文件夹 / 启动应用」。
    var onItemOpen: ((URL) -> Void)?
    /// 标题栏点击回调（应用面板用它返回上级）。
    var onTitleClick: (() -> Void)?

    @objc private func titleClicked() {
        onTitleClick?()
    }

    /// 当前面板的锚点矩形，供子面板（文件夹内容）定位。
    private(set) var anchor: NSRect = .zero
    private(set) var edge: Settings.Edge = .left

    func contains(_ point: NSPoint) -> Bool {
        isVisible && panel.frame.contains(point)
    }

    // MARK: - 展示

    func show(
        anchor: NSRect,
        edge: Settings.Edge,
        title: String?,
        entries: [GridEntry],
        emptyMessage: String,
        showsSearchField: Bool = false,
        onSearchTextChanged: ((String) -> Void)? = nil
    ) {
        gridView.emptyMessage = emptyMessage
        gridView.entries = entries
        self.anchor = anchor
        self.edge = edge
        self.currentTitle = title
        self.currentShowsSearch = showsSearchField
        self.onSearchTextChanged = onSearchTextChanged
        searchInput.stringValue = ""
        // 动态色在每次展示时按当前外观重新解析，避免系统切换深浅模式后颜色滞后。
        searchBox.layer?.backgroundColor = Self.searchBoxColor().cgColor

        relayout()

        if showsSearchField {
            // EdgeDock 是 LSUIElement 后台应用：非激活面板在应用未激活时无法成为
            // key window，检索框就收不到键盘。先激活应用（与打开启动台一致），
            // 再让面板成为 key 并把焦点交给检索框。
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            // 激活是异步的，窗口此时还没真正成为 key；本帧设 firstResponder 会被丢弃。
            // 延迟到下一 runloop，等键盘事件循环就绪后再设焦点。
            // 激活是异步的，本帧设 firstResponder 会被丢弃；延迟到下一 runloop，
            // 待窗口真正成为 key、键盘事件循环就绪后再把焦点交给检索框。
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isVisible, self.currentShowsSearch else { return }
                self.panel.makeKeyAndOrderFront(nil)
                self.panel.makeFirstResponder(self.searchInput)
            }
        } else {
            panel.orderFront(nil)
        }
        isVisible = true
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        startOutsideMonitor()
    }

    /// 检索时只更新网格内容，不重设面板位置与检索框焦点。
    func updateEntries(_ entries: [GridEntry], emptyMessage: String? = nil) {
        guard isVisible else { return }
        if let emptyMessage { gridView.emptyMessage = emptyMessage }
        gridView.entries = entries
        relayout()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// 依据当前条目重新计算网格、面板尺寸与弹出位置。
    private func relayout() {
        let entries = gridView.entries
        let columns = IconGridView.columns
        let cellWidth = IconGridView.cellWidth
        let cellHeight = IconGridView.cellHeight
        let contentWidth = cellWidth * CGFloat(columns)

        let totalRows = max(1, Int(ceil(Double(entries.count) / Double(columns))))
        let visibleRows = min(maxVisibleRows, max(1, totalRows))
        gridView.frame = NSRect(
            x: 0,
            y: 0,
            width: contentWidth,
            height: CGFloat(totalRows) * cellHeight
        )

        let panelWidth = contentWidth + sidePadding * 2
        let panelHeight = headerHeight + CGFloat(visibleRows) * cellHeight + bottomPadding
        panel.setContentSize(NSSize(width: panelWidth, height: panelHeight))

        // 面板从下往上排：网格在下，标题/检索框在上
        scrollView.frame = NSRect(
            x: sidePadding,
            y: bottomPadding,
            width: contentWidth,
            height: CGFloat(visibleRows) * cellHeight
        )

        titleLabel.isHidden = currentTitle == nil
        if let title = currentTitle {
            titleLabel.stringValue = title
            let y = currentShowsSearch ? panelHeight - 26 : panelHeight - headerHeight + 16
            titleLabel.frame = NSRect(x: sidePadding, y: y, width: contentWidth, height: 20)
        }

        searchBox.isHidden = !currentShowsSearch
        if currentShowsSearch {
            // 检索框垂直居中于顶部留白区，左右与网格对齐。
            let headerBottom = panelHeight - headerHeight
            let boxHeight = searchBox.frame.height
            searchBox.frame = NSRect(
                x: sidePadding + 8,
                y: headerBottom + (headerHeight - boxHeight) / 2 - (currentTitle == nil ? 0 : 10),
                width: contentWidth - 16,
                height: boxHeight
            )
        }

        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        var origin: NSPoint
        switch edge {
        case .bottom:
            // 与系统堆叠一致：贴着图标上方弹出，尽量不盖住 Dock
            origin = NSPoint(x: anchor.midX - panelWidth / 2, y: anchor.maxY + 10)
        case .left:
            origin = NSPoint(x: anchor.maxX + 10, y: anchor.midY - panelHeight / 2)
        case .right:
            origin = NSPoint(x: anchor.minX - panelWidth - 10, y: anchor.midY - panelHeight / 2)
        }
        origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - panelWidth - 8)
        origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - panelHeight - 8)
        panel.setFrameOrigin(origin)
    }

    func hide() {
        guard isVisible else { return }
        isVisible = false
        panel.orderOut(nil)
        if currentShowsSearch {
            searchInput.stringValue = ""
            panel.makeFirstResponder(nil)
        }
        stopOutsideMonitor()
    }

    // MARK: - 点击外部收起

    private func startOutsideMonitor() {
        stopOutsideMonitor()
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hide()
        }
    }

    private func stopOutsideMonitor() {
        if let monitor = outsideMonitor {
            NSEvent.removeMonitor(monitor)
            outsideMonitor = nil
        }
    }
}
