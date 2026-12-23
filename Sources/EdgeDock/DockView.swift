import AppKit

private final class TooltipBackground: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7)
        NSColor.black.withAlphaComponent(0.78).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

final class DockView: NSView {

    enum ResizeHandle {
        case none, lengthStart, lengthEnd, thickness
    }

    var items: [DockItem] = [] {
        didSet {
            // 列表重建后旧索引可能已错位，直接取消摇摆，避免晃到别的图标
            wobbleIndex = nil
            if draggingIndex == nil {
                currentScales = Array(repeating: 1, count: items.count)
                targetScales = currentScales
                hoveredIndex = nil
                updateTooltip()
            } else {
                // 拖动重排时保持当下的放大状态，避免每交换一次图标就整体回弹
                if currentScales.count != items.count {
                    currentScales = Array(repeating: 1, count: items.count)
                }
                targetScales = currentScales
            }
            needsDisplay = true
            onGeometryChange?()
        }
    }

    /// 应用路径 -> 角标文字。由控制器定时刷新，单独存放而不并进 items，
    /// 避免每两秒重建一次数组把放大状态和悬停状态冲掉。
    private var badgeTexts: [String: String] = [:]

    /// 用新的角标结果替换当前值；没有变化就不重绘。
    func applyBadges(_ texts: [String: String]) {
        guard texts != badgeTexts else { return }
        badgeTexts = texts
        needsDisplay = true
    }

    var onGeometryChange: (() -> Void)?
    var onMouseActivity: (() -> Void)?
    var onMouseLeave: (() -> Void)?
    /// 点击下载目录图标，回传图标在屏幕坐标系中的矩形，供弹出文件堆叠面板定位。
    var onDownloadsClick: ((NSRect) -> Void)?
    /// 点击应用面板图标，回传图标矩形，供弹出自建应用面板定位。
    var onLauncherClick: ((NSRect) -> Void)?
    /// 点击普通应用图标时回调（用于收起下载堆叠面板）。
    var onOtherItemClick: (() -> Void)?
    /// 文件被拖入废纸篓后回调，用于刷新图标与列表。
    var onFilesTrashed: (() -> Void)?
    /// 图标缩放导致内容总宽变化时通知控制器同步窗口长度。
    var onPreferredLengthChange: ((CGFloat) -> Void)?
    private(set) var isResizing = false

    override var isFlipped: Bool { true }

    /// 主屏沿 Dock 排列方向的长度。EdgeDock 固定贴主屏，故取 screens[0]。
    private var screenAxisLength: CGFloat {
        let screen = NSScreen.screens.first ?? NSScreen.main
        return Settings.shared.edge == .bottom
            ? (screen?.frame.width ?? 1440)
            : (screen?.frame.height ?? 900)
    }

    /// 两端各留 8pt 后，可供图标排列的最大长度。
    private var usableAxisLength: CGFloat { max(120, screenAxisLength - 16) }

    /// 偏好里设置的原始间距（未做放不下的适配）。
    private var rawSpacing: CGFloat { CGFloat(Settings.shared.dockSpacing) }
    /// 实际间距：图标装不下时随图标一起等比缩小。
    private var spacing: CGFloat { rawSpacing * fitScale }
    private let padding: CGFloat = 10
    private let stretch: CGFloat = 95
    private let handleInset: CGFloat = 10

    private var maximumScale: CGFloat { CGFloat(Settings.shared.magnification) }

    private var thickness: CGFloat {
        Settings.shared.mode == .dock
            ? CGFloat(Settings.shared.dockThickness)
            : CGFloat(Settings.shared.panelThickness)
    }

    /// 背景厚度决定的原始图标边长，尚未考虑屏幕是否放得下。
    private var rawDockIconSize: CGFloat { max(24, thickness - 20) }

    /// 图标多到按原尺寸排不下时的缩放比例，同时作用于图标边长与间距。
    /// 以「全部图标 1 倍排列 + 两侧留白」的总长为基准，超出可用长度就等比缩小。
    private var fitScale: CGFloat {
        let count = max(items.count, 1)
        let raw = CGFloat(count) * (rawDockIconSize + rawSpacing) - rawSpacing + padding * 2
        guard raw > usableAxisLength else { return 1 }
        // 下限 0.3：图标再多也不压成看不见的小点。
        return max(0.3, usableAxisLength / raw)
    }

    /// Dock 正常状态（未放大）下的图标边长，已含放不下时的缩小。
    private var dockIconSize: CGFloat { rawDockIconSize * fitScale }
    /// 放大到极限时的边长，窗口要为它预留空间，否则图标会被窗口边缘裁掉。
    private var dockMaxIconSize: CGFloat { dockIconSize * maximumScale }
    /// Dock 窗口在厚度方向的长度：背景厚度 + 放大溢出区。
    var dockWindowCross: CGFloat { dockMaxIconSize + 20 }

    /// 面板形态下未适配的图标边长与适配比例。
    private var rawPanelIconSize: CGFloat { min(max(thickness - 24, 24), 48) }
    private var panelFitScale: CGFloat {
        let count = max(items.count, 1)
        let ratio = Settings.shared.panelLengthRatio ?? 1
        let usable = screenAxisLength * CGFloat(ratio) - 16
        let raw = CGFloat(count) * (rawPanelIconSize + 14)
        guard raw > usable, usable > 0 else { return 1 }
        return max(0.3, usable / raw)
    }
    private var panelIconSize: CGFloat { rawPanelIconSize * panelFitScale }

    /// Dock 背景在视图坐标（isFlipped）中的矩形：窗口比它大出一截，用于容纳放大的图标。
    var dockBackgroundRect: CGRect {
        switch Settings.shared.edge {
        case .bottom:
            return CGRect(x: 0, y: bounds.height - thickness, width: bounds.width, height: thickness)
        case .left:
            return CGRect(x: 0, y: 0, width: thickness, height: bounds.height)
        case .right:
            return CGRect(x: bounds.width - thickness, y: 0, width: thickness, height: bounds.height)
        }
    }

    private var mouseLocation: NSPoint?
    private var currentScales: [CGFloat] = []
    private var targetScales: [CGFloat] = []
    private var animationTimer: Timer?
    private var hoveredIndex: Int?
    private var hoveredHandle: ResizeHandle = .none
    private var activeHandle: ResizeHandle = .none
    private var dragStartMouse: NSPoint = .zero
    private var dragStartFrame: NSRect = .zero
    private var dragStartSpacing: CGFloat = 8
    /// 拖拽厚度手柄时的起始背景厚度（Dock 形态）。
    private var dragStartThickness: CGFloat = 64
    /// 拖放文件时停留的目标图标索引（目前仅废纸篓接受）。
    private var dragTargetIndex: Int?
    /// 按下但尚未松手的图标索引（松手才算一次点击）。
    private var pressedIndex: Int?
    /// 正在被拖动重排的图标索引。
    private var draggingIndex: Int?
    /// 被拖起图标当前的鼠标位置（视图坐标）。
    private var dragPoint: NSPoint?
    private var pressPoint: NSPoint = .zero
    /// 超过这个位移才判定为拖动，否则视为点击。
    private let reorderThreshold: CGFloat = 4
    /// 悬停多久后弹窗口缩略图。
    private let previewDelay: TimeInterval = 0.35
    private var previewTimer: Timer?
    /// 鼠标掠过图标间隙时的宽限定时器：短暂离开不立刻收，避免浮层闪动。
    private var previewHideTimer: Timer?
    private var previewIndex: Int?
    /// 正在显示播放控制按钮的图标索引；悬停期间不重复定位，避免浮层抖动。
    private var mediaControlsIndex: Int?
    /// 点击反馈：正在左右摇摆的图标索引，nil 表示无。
    private var wobbleIndex: Int?
    /// 本次摇摆的起始时间（参考纪元秒）。
    private var wobbleStart: TimeInterval = 0
    /// 摇摆时长：约 2.5 个来回后归零。
    private let wobbleDuration: TimeInterval = 0.55

    /// 是否正在拖动排序（用于拖动期间禁止 Dock 自动收起）。
    var isReordering: Bool { draggingIndex != nil }

    private lazy var tooltipPanel: NSPanel = {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 190, height: 28),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 2)

        let background = TooltipBackground(frame: panel.contentView!.bounds)
        panel.contentView = background

        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 8, y: 5, width: 174, height: 18)
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.drawsBackground = false
        label.isBezeled = false
        label.tag = 1
        background.addSubview(label)
        return panel
    }()

    // MARK: - Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    deinit {
        animationTimer?.invalidate()
        previewTimer?.invalidate()
        tooltipPanel.orderOut(nil)
        WindowPreviewController.shared.hide()
        MediaControlsController.shared.hide()
    }

    // MARK: - Sizing

    /// 图标按 1 倍排列时的实际占用 + 两侧固定留白，Dock 默认长度严格贴合图标数。
    /// 图标过多时尺寸已由 fitScale 缩小，这里再以屏幕可用长度封顶。
    private var staticDesiredLength: CGFloat {
        let count = max(items.count, 1)
        let length = CGFloat(count) * (dockIconSize + spacing) - spacing + padding * 2
        return min(length, usableAxisLength)
    }

    /// 计入实时缩放的内容长度。放大时窗口随之伸展，但不越过屏幕可用长度。
    private var currentDesiredLength: CGFloat {
        let count = max(items.count, 1)
        let scales = currentScales.count == items.count
            ? currentScales
            : Array(repeating: 1, count: count)
        var total: CGFloat = 0
        for scale in scales { total += dockIconSize * scale + spacing }
        let length = max(110, total - spacing + padding * 2)
        return min(length, usableAxisLength)
    }

    /// 窗口位置变化后重新读取鼠标在视图中的坐标，避免缩放中心漂移。
    func syncMouseLocation() {
        guard window != nil else { return }
        mouseLocation = convert(NSEvent.mouseLocation, from: nil)
    }

    func preferredWindowSize(for screen: NSScreen) -> NSSize {
        let horizontal = Settings.shared.edge == .bottom
        let screenLength = horizontal ? screen.frame.width : screen.frame.height
        var along: CGFloat
        var cross: CGFloat

        if Settings.shared.mode == .panel {
            // 按比例铺满所在屏幕：内置屏与各种分辨率的外接屏上，面板与屏幕的留白关系一致。
            if let ratio = Settings.shared.panelLengthRatio {
                along = screenLength * CGFloat(ratio)
            } else {
                along = screenLength
            }
            cross = thickness
        } else {
            along = currentDesiredLength
            // 高度按正常图标确定，多出来的一段只用于容纳放大后的图标（透明，不显示背景）。
            cross = dockWindowCross
        }

        return horizontal
            ? NSSize(width: along, height: cross)
            : NSSize(width: cross, height: along)
    }

    // MARK: - Layout

    private func baseCenter(for index: Int, axisLength: CGFloat) -> CGFloat {
        let step = (Settings.shared.mode == .dock ? dockIconSize : panelIconSize) + spacing
        let total = CGFloat(items.count) * step - spacing
        let start = max(0, (axisLength - total) / 2)
        return start + CGFloat(index) * step + step / 2
    }

    private func currentRects() -> [CGRect] {
        let count = items.count
        guard count > 0 else { return [] }

        let horizontal = Settings.shared.edge == .bottom
        let axisLength = horizontal ? bounds.width : bounds.height
        let crossLength = horizontal ? bounds.height : bounds.width

        if Settings.shared.mode == .panel {
            return panelRects(count: count, axisLength: axisLength, crossLength: crossLength, horizontal: horizontal)
        }

        let scales = currentScales.count == count
            ? currentScales
            : Array(repeating: 1, count: count)
        let base = dockIconSize

        var total: CGFloat = 0
        for scale in scales { total += base * scale + spacing }
        // 放大后总长若超过窗口可用绘制长度，等比收敛放大倍数，让每个图标
        // 完整落在窗口内。图标多到必须靠 fitScale 缩小才能放下时，优先保证
        // 全部显示，放大效果相应减弱。
        let drawable = max(1, axisLength - padding * 2 + spacing)
        let sumSizes = total - CGFloat(count) * spacing
        let compress: CGFloat = (sumSizes > 0 && total > drawable)
            ? max(0, (drawable - CGFloat(count) * spacing) / sumSizes)
            : 1
        var cursor = (axisLength - min(total, drawable)) / 2 + spacing / 2

        var rects: [CGRect] = []
        for scale in scales {
            let size = base * scale * compress
            let rect: CGRect
            if horizontal {
                // 贴屏幕底边对齐，放大时向上（窗口内）伸展
                rect = CGRect(x: cursor, y: crossLength - 10 - size, width: size, height: size)
            } else if Settings.shared.edge == .left {
                // 贴屏幕左侧背景内沿，放大时向右伸展，避免被屏幕边缘切掉
                rect = CGRect(x: 10, y: cursor, width: size, height: size)
            } else {
                rect = CGRect(x: crossLength - 10 - size, y: cursor, width: size, height: size)
            }
            rects.append(rect)
            cursor += size + spacing
        }
        return rects
    }

    private func panelRects(count: Int, axisLength: CGFloat, crossLength: CGFloat, horizontal: Bool) -> [CGRect] {
        let icon = panelIconSize
        let cell = icon + 14 * panelFitScale
        let total = CGFloat(count) * cell
        let start: CGFloat
        switch Settings.shared.panelAlignment {
        case .center:
            start = max(0, (axisLength - total) / 2)
        case .leading:
            start = 0
        case .trailing:
            start = max(0, axisLength - total)
        }
        let showLabel = horizontal && crossLength >= 56
        let iconCross = showLabel ? 4 : max(0, (crossLength - icon) / 2)

        return (0..<count).map { index in
            let position = start + CGFloat(index) * cell
            let iconAlong = position + (cell - icon) / 2
            return horizontal
                ? CGRect(x: iconAlong, y: iconCross, width: icon, height: icon)
                : CGRect(x: iconCross, y: iconAlong, width: icon, height: icon)
        }
    }

    // MARK: - Magnification

    private func updateTargetScales() {
        let count = items.count
        guard count > 0 else {
            targetScales = []
            return
        }
        if currentScales.count != count {
            currentScales = Array(repeating: 1, count: count)
        }

        guard Settings.shared.mode == .dock, let mouse = mouseLocation else {
            targetScales = Array(repeating: 1, count: count)
            return
        }

        // 拖动排序期间冻结放大，保证各图标位置稳定，交换才不会来回跳动
        guard draggingIndex == nil else { return }

        let horizontal = Settings.shared.edge == .bottom
        let axisLength = horizontal ? bounds.width : bounds.height
        let mouseAxis = horizontal ? mouse.x : mouse.y

        targetScales = (0..<count).map { index in
            let distance = mouseAxis - baseCenter(for: index, axisLength: axisLength)
            let exponent = -Double(distance * distance) / (2 * Double(stretch * stretch))
            return 1 + (maximumScale - 1) * CGFloat(exp(exponent))
        }
    }

    private func startAnimation() {
        guard animationTimer == nil else { return }
        animationTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.stepAnimation()
        }
    }

    private func stepAnimation() {
        let count = items.count
        guard targetScales.count == count else {
            animationTimer?.invalidate()
            animationTimer = nil
            return
        }

        var needsMore = false
        for index in 0..<count {
            let difference = targetScales[index] - currentScales[index]
            if abs(difference) > 0.004 {
                currentScales[index] += difference * 0.4
                needsMore = true
            } else {
                currentScales[index] = targetScales[index]
            }
        }
        // 摇摆衰减到头就归位；未到头则让动画循环继续转下去
        if wobbleIndex != nil {
            let elapsed = Date().timeIntervalSinceReferenceDate - wobbleStart
            if elapsed >= wobbleDuration {
                wobbleIndex = nil
            } else {
                needsMore = true
            }
        }

        needsDisplay = true
        if Settings.shared.mode == .dock {
            onPreferredLengthChange?(currentDesiredLength)
        }

        if !needsMore {
            animationTimer?.invalidate()
            animationTimer = nil
        }
    }

    /// 当前时刻该图标的摇摆角度（度）。衰减正弦，约 2.5 个来回后归零。
    private func wobbleAngle(for index: Int) -> CGFloat {
        guard wobbleIndex == index else { return 0 }
        let elapsed = Date().timeIntervalSinceReferenceDate - wobbleStart
        guard elapsed >= 0, elapsed < wobbleDuration else { return 0 }
        let progress = elapsed / wobbleDuration
        let decay = 1 - progress
        return CGFloat(sin(progress * .pi * 5) * 12 * decay)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let rects = currentRects()
        // 特殊项（下载/废纸篓）之前的索引；分隔线画在最后一个普通应用之后
        let firstSpecialIndex = items.firstIndex { $0.isSpecial }
        let horizontal = Settings.shared.edge == .bottom
        let isPanel = Settings.shared.mode == .panel
        let showLabel = isPanel && horizontal && bounds.height >= 56

        for (index, item) in items.enumerated() {
            guard index < rects.count else { break }
            let cell = rects[index]

            // 被拖起的图标不在槽位里画，改为跟随鼠标单独绘制
            if index == draggingIndex { continue }

            if dragTargetIndex == index {
                drawDropHighlight(in: cell)
            }

            // 点击反馈：摇摆中的图标绕自身中心做小角度摆动
            let angle = wobbleAngle(for: index)
            let wobbling = angle != 0
            if wobbling {
                NSGraphicsContext.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by: cell.midX, yBy: cell.midY)
                transform.rotate(byDegrees: angle)
                transform.translateX(by: -cell.midX, yBy: -cell.midY)
                transform.concat()
            }

            if isPanel {
                if hoveredIndex == index {
                    let highlight = NSBezierPath(roundedRect: cell.insetBy(dx: -3, dy: -3), xRadius: 8, yRadius: 8)
                    NSColor.white.withAlphaComponent(0.16).setFill()
                    highlight.fill()
                }
                item.icon.draw(in: cell)
                drawPanelIndicator(for: item, in: cell)
            } else {
                item.icon.draw(in: cell.insetBy(dx: 2, dy: 2))
                drawIndicator(for: item, in: cell, horizontal: horizontal)
            }

            drawBadge(for: item, in: isPanel ? cell : cell.insetBy(dx: 2, dy: 2))

            if wobbling { NSGraphicsContext.restoreGraphicsState() }

            // 标签保持水平，不随图标摆动
            if isPanel, showLabel {
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineBreakMode = .byTruncatingTail
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10),
                    .foregroundColor: NSColor.white.withAlphaComponent(0.9),
                    .paragraphStyle: paragraph
                ]
                let labelRect = CGRect(
                    x: cell.minX - 12,
                    y: cell.maxY + 5,
                    width: cell.width + 24,
                    height: 14
                )
                (item.name as NSString).draw(in: labelRect, withAttributes: attributes)
            }

            // 下载/废纸篓与前面的应用之间画分隔线
            // 常驻应用与运行中的应用之间不再画分隔线
            if let specialIndex = firstSpecialIndex, index == specialIndex - 1 {
                drawSeparator(after: cell, horizontal: horizontal, isPanel: isPanel)
            }
        }

        // 拖起的图标浮在最上层
        if let index = draggingIndex, index < items.count, let point = dragPoint {
            let base = rects.indices.contains(index) ? rects[index].width : panelIconSize
            drawLiftedItem(items[index], at: point, baseSize: base)
        }

        if hoveredHandle != .none { drawResizeHint() }
    }

    /// 拖动中的图标：略放大并带投影，像是从 Dock 上被拿起来。
    private func drawLiftedItem(_ item: DockItem, at point: NSPoint, baseSize: CGFloat) {
        let size = baseSize * 1.08
        // 窗口只有一条的高度，纵向拖远时把图标收在可视范围内，避免被裁掉
        let margin = size / 2 + 2
        let center = NSPoint(
            x: min(max(point.x, margin), max(margin, bounds.width - margin)),
            y: min(max(point.y, margin), max(margin, bounds.height - margin))
        )
        let rect = CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: 6)
        shadow.set()
        item.icon.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// 拖放文件悬停在废纸篓上时的高亮。
    private func drawDropHighlight(in cell: CGRect) {
        let rect = cell.insetBy(dx: -4, dy: -4)
        let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        NSColor.white.withAlphaComponent(0.22).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.55).setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }

    /// 图标右上角的红色数字角标。
    private func drawBadge(for item: DockItem, in iconRect: CGRect) {
        guard let key = BadgeReader.lookupKey(for: item),
              let text = badgeTexts[key] else { return }

        // 字号跟着图标走，约占图标边长的三成，不随放大无限变大
        let fontSize = max(8.5, min(iconRect.width * 0.22, 12))
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)

        let height = fontSize * 1.45
        let width = max(height, textSize.width + fontSize * 0.8)
        // 贴合图标右上角：横向略微外探，纵向压在图标上沿（isFlipped，minY 是上边）
        var rect = CGRect(
            x: iconRect.maxX - width * 0.7,
            y: iconRect.minY - height * 0.42,
            width: width,
            height: height
        )
        // 贴着窗口边缘时往里让一点，避免角标被裁掉
        rect.origin.x = min(rect.origin.x, bounds.width - width - 1)
        rect.origin.y = max(rect.origin.y, 1)

        let badgePath = NSBezierPath(roundedRect: rect, xRadius: height / 2, yRadius: height / 2)
        // 红色底加一圈半透明白边，压在深色图标上也能看清轮廓
        NSColor.systemRed.setFill()
        badgePath.fill()
        NSColor.white.withAlphaComponent(0.8).setStroke()
        badgePath.lineWidth = 1
        badgePath.stroke()

        let textRect = CGRect(
            x: rect.midX - textSize.width / 2,
            y: rect.midY - textSize.height / 2,
            width: textSize.width,
            height: textSize.height
        )
        (text as NSString).draw(in: textRect, withAttributes: attributes)
    }

    private func drawPanelIndicator(for item: DockItem, in cell: CGRect) {        guard item.isRunning else { return }
        let dot = CGRect(x: cell.maxX - 6, y: cell.maxY - 6, width: 4, height: 4)
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSBezierPath(ovalIn: dot).fill()
    }

    private func drawIndicator(for item: DockItem, in cell: CGRect, horizontal: Bool) {
        guard item.isRunning else { return }
        let size: CGFloat = 4
        let dot: CGRect
        if horizontal {
            dot = CGRect(x: cell.midX - size / 2, y: cell.maxY - 5, width: size, height: size)
        } else {
            dot = CGRect(x: cell.maxX - 2, y: cell.midY - size / 2, width: size, height: size)
        }
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSBezierPath(ovalIn: dot).fill()
    }

    private func drawSeparator(after cell: CGRect, horizontal: Bool, isPanel: Bool) {
        let path = NSBezierPath()
        path.lineWidth = 1
        NSColor.white.withAlphaComponent(0.35).setStroke()
        // Dock 形态下缩进按背景而不是窗口：窗口上下（左右）多出的是透明放大区
        let area = isPanel ? bounds : dockBackgroundRect
        if horizontal {
            let x = cell.maxX + (isPanel ? 7 : spacing / 2)
            path.move(to: NSPoint(x: x, y: area.minY + 10))
            path.line(to: NSPoint(x: x, y: area.maxY - 10))
        } else {
            let y = cell.maxY + (isPanel ? 7 : spacing / 2)
            path.move(to: NSPoint(x: area.minX + 10, y: y))
            path.line(to: NSPoint(x: area.maxX - 10, y: y))
        }
        path.stroke()
    }

    private func drawResizeHint() {
        let path = NSBezierPath()
        path.lineWidth = 2
        NSColor.white.withAlphaComponent(0.55).setStroke()
        switch hoveredHandle {
        case .lengthStart:
            if Settings.shared.edge == .bottom {
                path.move(to: NSPoint(x: 4, y: 12))
                path.line(to: NSPoint(x: 4, y: bounds.height - 12))
            } else {
                path.move(to: NSPoint(x: 12, y: 4))
                path.line(to: NSPoint(x: bounds.width - 12, y: 4))
            }
        case .lengthEnd:
            if Settings.shared.edge == .bottom {
                path.move(to: NSPoint(x: bounds.width - 4, y: 12))
                path.line(to: NSPoint(x: bounds.width - 4, y: bounds.height - 12))
            } else {
                path.move(to: NSPoint(x: 12, y: bounds.height - 4))
                path.line(to: NSPoint(x: bounds.width - 12, y: bounds.height - 4))
            }
        case .thickness:
            let isDock = Settings.shared.mode == .dock
            if Settings.shared.edge == .bottom {
                let y = isDock ? bounds.height - thickness + 4 : 4
                path.move(to: NSPoint(x: 12, y: y))
                path.line(to: NSPoint(x: bounds.width - 12, y: y))
            } else if Settings.shared.edge == .left {
                let x = isDock ? thickness - 4 : bounds.width - 4
                path.move(to: NSPoint(x: x, y: 12))
                path.line(to: NSPoint(x: x, y: bounds.height - 12))
            } else {
                let x = isDock ? bounds.width - thickness + 4 : 4
                path.move(to: NSPoint(x: x, y: 12))
                path.line(to: NSPoint(x: x, y: bounds.height - 12))
            }
        case .none:
            return
        }
        path.stroke()
    }

    // MARK: - Tooltip

    /// 供窗口控制器在主窗口收起时一并收掉名称提示，避免半截浮层残留在屏幕上。
    func hideTooltip() {
        tooltipPanel.orderOut(nil)
        clearPreview()
        hideMediaControls()
    }

    private func updateTooltip() {
        guard let index = hoveredIndex,
              index < items.count,
              let window = window else {
            tooltipPanel.orderOut(nil)
            clearPreview()
            hideMediaControls()
            return
        }

        let item = items[index]

        // 播放器：悬停时弹出播放控制按钮，替代名称提示与窗口缩略图；
        // 只在切换图标时重新定位，悬停期间的鼠标移动不打扰浮层。
        if Settings.shared.showMediaControls, item.isRunning, MediaPlayerCatalog.isPlayer(item) {
            tooltipPanel.orderOut(nil)
            if mediaControlsIndex != index {
                mediaControlsIndex = index
                let rects = currentRects()
                guard index < rects.count else { return }
                let anchor = window.convertToScreen(convert(rects[index], to: nil))
                MediaControlsController.shared.show(
                    for: item,
                    anchor: anchor,
                    edge: Settings.shared.edge,
                    container: window.frame
                )
            }
            schedulePreviewHide()
            return
        }
        mediaControlsIndex = nil
        MediaControlsController.shared.hide()

        let label = tooltipPanel.contentView?.viewWithTag(1) as? NSTextField
        label?.stringValue = items[index].name

        let rects = currentRects()
        guard index < rects.count else { return }
        let screenRect = window.convertToScreen(convert(rects[index], to: nil))

        let origin: NSPoint
        switch Settings.shared.edge {
        case .bottom:
            origin = NSPoint(
                x: screenRect.midX - tooltipPanel.frame.width / 2,
                y: screenRect.maxY + 8
            )
        case .left:
            origin = NSPoint(
                x: screenRect.maxX + 8,
                y: screenRect.midY - tooltipPanel.frame.height / 2
            )
        case .right:
            origin = NSPoint(
                x: screenRect.minX - tooltipPanel.frame.width - 8,
                y: screenRect.midY - tooltipPanel.frame.height / 2
            )
        }
        tooltipPanel.setFrameOrigin(origin)
        tooltipPanel.orderFront(nil)
        refreshPreview()
    }

    // MARK: - 窗口缩略图

    /// 悬停在运行中的应用图标上，稍等片刻弹出它的窗口缩略图；
    /// 功能关闭或该应用没有窗口时，只保留名称提示。Dock 与面板两种形态都适用。
    private func refreshPreview() {
        guard Settings.shared.showWindowPreviews,
              let index = hoveredIndex,
              index < items.count,
              items[index].kind == .app,
              // 播放器走播放控制按钮，不叠加窗口缩略图
              !MediaPlayerCatalog.isPlayer(items[index]),
              let pid = items[index].runningApp?.processIdentifier,
              pid > 0 else {
            schedulePreviewHide()
            return
        }

        previewHideTimer?.invalidate()
        previewHideTimer = nil

        // 已排程或已显示的就是这个图标，不必重来
        if previewIndex == index {
            if WindowPreviewController.shared.isShowing {
                tooltipPanel.orderOut(nil)
            }
            return
        }

        clearPreview()
        previewIndex = index
        previewTimer = Timer.scheduledTimer(withTimeInterval: previewDelay, repeats: false) { [weak self] _ in
            self?.presentPreview(for: index, pid: pid)
        }
    }

    private func presentPreview(for index: Int, pid: pid_t) {
        previewTimer?.invalidate()
        previewTimer = nil
        guard let window,
              index < items.count,
              index == hoveredIndex,
              items[index].kind == .app else { return }

        let previews = WindowPreviewController.windows(for: pid)
        guard !previews.isEmpty else { return }

        let rects = currentRects()
        guard index < rects.count else { return }
        let anchor = window.convertToScreen(convert(rects[index], to: nil))
        WindowPreviewController.shared.show(
            previews,
            anchor: anchor,
            edge: Settings.shared.edge,
            container: window.frame
        )
        tooltipPanel.orderOut(nil)
    }

    /// 鼠标刚离开图标时先等一会：掠过图标之间的间隙不该让浮层闪一下。
    private func schedulePreviewHide() {
        guard previewHideTimer == nil else { return }
        previewHideTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.previewHideTimer = nil
            // 鼠标正移向播放控制浮层时不要收起——浮层有自己的命中延伸区
            if MediaControlsController.shared.contains(NSEvent.mouseLocation) { return }
            let stillOnItem: Bool = {
                guard let index = self.hoveredIndex, index < self.items.count else { return false }
                return self.items[index].kind == .app && self.items[index].runningApp != nil
            }()
            if !stillOnItem { self.clearPreview() }
        }
    }

    private func clearPreview() {
        previewHideTimer?.invalidate()
        previewHideTimer = nil
        previewTimer?.invalidate()
        previewTimer = nil
        previewIndex = nil
        WindowPreviewController.shared.hide()
        hideMediaControls()
    }

    /// 收起播放控制浮层并忘掉当前索引。
    private func hideMediaControls() {
        mediaControlsIndex = nil
        MediaControlsController.shared.hide()
    }

    // MARK: - Resize handles

    private func handle(at point: NSPoint) -> ResizeHandle {
        let inset = handleInset
        let horizontal = Settings.shared.edge == .bottom
        let isDock = Settings.shared.mode == .dock

        if horizontal {
            if point.x <= inset { return .lengthStart }
            if point.x >= bounds.width - inset { return .lengthEnd }
            // Dock 形态下窗口顶部是留给放大的透明区，厚度手柄要跟背景内沿走
            let edgeY: CGFloat = isDock ? bounds.height - thickness : 0
            if abs(point.y - edgeY) <= inset { return .thickness }
        } else {
            if point.y <= inset { return .lengthStart }
            if point.y >= bounds.height - inset { return .lengthEnd }
            let edgeX: CGFloat
            switch Settings.shared.edge {
            case .left: edgeX = isDock ? thickness : bounds.width
            case .right: edgeX = isDock ? bounds.width - thickness : 0
            case .bottom: edgeX = 0
            }
            if abs(point.x - edgeX) <= inset { return .thickness }
        }
        return .none
    }

    private func updateCursor(for handle: ResizeHandle) {
        let horizontal = Settings.shared.edge == .bottom
        switch handle {
        case .lengthStart, .lengthEnd:
            if horizontal { NSCursor.resizeLeftRight.set() } else { NSCursor.resizeUpDown.set() }
        case .thickness:
            if horizontal { NSCursor.resizeUpDown.set() } else { NSCursor.resizeLeftRight.set() }
        case .none:
            NSCursor.arrow.set()
        }
    }

    // MARK: - Mouse events

    private func itemIndex(at point: NSPoint) -> Int? {
        let rects = currentRects()
        for (index, rect) in rects.enumerated() where rect.contains(point) {
            return index
        }

        // 图标之间有空隙，鼠标落在空隙里不该算「没悬停」——否则名称提示和
        // 窗口缩略图会在两个图标之间闪烁。这里把空隙归给沿边方向最近的图标，
        // 但横向（条的方向）不能跑出去，免得贴着整条面板都算命中。
        let horizontal = Settings.shared.edge == .bottom
        var best: (index: Int, distance: CGFloat)?
        for (index, rect) in rects.enumerated() {
            let withinBand = horizontal
                ? (point.y >= rect.minY - 6 && point.y <= rect.maxY + 6)
                : (point.x >= rect.minX - 6 && point.x <= rect.maxX + 6)
            guard withinBand else { continue }
            let distance = horizontal ? abs(point.x - rect.midX) : abs(point.y - rect.midY)
            let limit = (horizontal ? rect.width : rect.height) / 2 + spacing / 2 + 2
            guard distance <= limit else { continue }
            if best == nil || distance < best!.distance {
                best = (index, distance)
            }
        }
        return best?.index
    }

    override func mouseMoved(with event: NSEvent) {
        // 鼠标移向播放控制浮层时保持悬停状态，别用 itemIndex 重算（浮层在窗口外算不出图标）
        if MediaControlsController.shared.contains(NSEvent.mouseLocation) { return }
        let point = convert(event.locationInWindow, from: nil)
        mouseLocation = point

        let newHandle = handle(at: point)
        if newHandle != hoveredHandle {
            hoveredHandle = newHandle
            updateCursor(for: newHandle)
            needsDisplay = true
        }

        let newHover = itemIndex(at: point)
        if newHover != hoveredIndex {
            hoveredIndex = newHover
            updateTooltip()
        } else if hoveredIndex != nil {
            updateTooltip()
        }

        onMouseActivity?()
        updateTargetScales()
        startAnimation()
    }

    /// 由控制器的全局鼠标监听驱动。视图自身的 mouseMoved 只在窗口处于前台时可靠，
    /// 而 Dock 是浮动窗口、常常不是前台应用，所以悬停判定也走这里再算一次。
    func refreshHoverFromGlobalMouse() {
        guard let window, !isResizing, draggingIndex == nil else { return }
        let screenPoint = NSEvent.mouseLocation
        // 直接用窗口矩形换算到视图坐标：convert(_:from:) 会带上内容视图的偏移，对不上图标
        let frame = window.frame
        let point = NSPoint(
            x: screenPoint.x - frame.minX,
            y: frame.maxY - screenPoint.y
        )
        let inside = window.frame.contains(screenPoint) && bounds.contains(point)
        // 鼠标移到播放控制浮层上不算离开 Dock：浮层紧贴图标，
        // 用户正要点按钮，此时收起 Dock 或清掉悬停都会让浮层悬空消失。
        let overControls = MediaControlsController.shared.contains(screenPoint)

        // 鼠标已在浮层或通往浮层的空隙上：保持悬停状态原样，不要重算 hover。
        // 这段区域可能仍在 Dock 窗口内（图标右缘之外），itemIndex 会算出 nil，
        // 或浮层在窗口外同样算出 nil——两种情况都会把浮层误收掉。
        // contains 在浮层未显示时恒为 false，因此不影响平时的图标切换。
        if overControls { return }

        guard inside || overControls else {
            guard hoveredIndex != nil else { return }
            mouseLocation = nil
            hoveredIndex = nil
            hoveredHandle = .none
            updateTooltip()
            updateTargetScales()
            startAnimation()
            needsDisplay = true
            return
        }

        mouseLocation = point
        let newHover = itemIndex(at: point)
        guard newHover != hoveredIndex else { return }
        hoveredIndex = newHover
        updateTooltip()
        updateTargetScales()
        startAnimation()
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        // 鼠标移出 Dock 窗口去点浮层按钮时也会触发 mouseExited。
        // 若此刻正落在浮层（含延伸命中区）上，保持悬停状态，别把浮层收掉。
        if MediaControlsController.shared.contains(NSEvent.mouseLocation) { return }
        mouseLocation = nil
        hoveredIndex = nil
        hoveredHandle = .none
        updateCursor(for: .none)
        updateTooltip()
        onMouseLeave?()
        updateTargetScales()
        startAnimation()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let handle = self.handle(at: point)
        clearPreview()

        if handle != .none {
            activeHandle = handle
            isResizing = true
            dragStartMouse = NSEvent.mouseLocation
            dragStartFrame = window?.frame ?? .zero
            dragStartSpacing = spacing
            dragStartThickness = thickness
            return
        }

        guard let index = itemIndex(at: point), index < items.count else { return }
        // 点击动作延迟到松手时执行：按下后若移动超过阈值，就转为拖动排序
        pressedIndex = index
        pressPoint = point
    }

    /// 松手时才算一次点击，这样按下即拖不会误启动应用。
    private func performClick(at index: Int) {
        guard index < items.count else { return }
        let item = items[index]

        // 点击反馈：图标左右摆动一下，再执行实际动作
        wobbleIndex = index
        wobbleStart = Date().timeIntervalSinceReferenceDate
        startAnimation()

        // 下载目录与应用面板：像原生 Dock 一样弹出贴边网格面板
        if item.kind == .downloads || item.kind == .launcher {
            guard let window, index < currentRects().count else { return }
            let rect = currentRects()[index]
            let anchor = window.convertToScreen(convert(rect, to: nil))
            if item.kind == .downloads {
                onDownloadsClick?(anchor)
            } else {
                onLauncherClick?(anchor)
            }
            return
        }

        onOtherItemClick?()
        AppCollector.shared.launch(item)
    }

    // MARK: - Drag & drop（拖入废纸篓即删除）

    private func canAcceptFiles(_ sender: NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )
    }

    private func updateDragTarget(_ sender: NSDraggingInfo) {
        let point = convert(sender.draggingLocation, from: nil)
        if let index = itemIndex(at: point), items[index].kind == .trash {
            if dragTargetIndex != index {
                dragTargetIndex = index
                needsDisplay = true
            }
        } else {
            clearDragTarget()
        }
    }

    private func clearDragTarget() {
        guard dragTargetIndex != nil else { return }
        dragTargetIndex = nil
        needsDisplay = true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard canAcceptFiles(sender) else { return [] }
        updateDragTarget(sender)
        return dragTargetIndex == nil ? [] : .generic
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard canAcceptFiles(sender) else { return [] }
        updateDragTarget(sender)
        return dragTargetIndex == nil ? [] : .generic
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        clearDragTarget()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        canAcceptFiles(sender) && dragTargetIndex != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard canAcceptFiles(sender), dragTargetIndex != nil else { return false }
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        clearDragTarget()
        guard !urls.isEmpty else { return false }
        NSWorkspace.shared.recycle(urls) { [weak self] _, _ in
            DispatchQueue.main.async { self?.onFilesTrashed?() }
        }
        return true
    }

    override func mouseDragged(with event: NSEvent) {
        onMouseActivity?()

        // 非调整尺寸时，拖动即为排序图标
        if activeHandle == .none {
            performReorderDrag(with: event)
            return
        }

        guard let window = window else { return }

        let current = NSEvent.mouseLocation
        let dx = current.x - dragStartMouse.x
        let dy = current.y - dragStartMouse.y
        let horizontal = Settings.shared.edge == .bottom
        // EdgeDock 固定贴主屏，边界一律按 screens[0] 算；窗口若曾漂到副屏，
        // window.screen 就不可信。
        let primaryFrame = NSScreen.screens[0].frame
        let screenLength = horizontal
            ? primaryFrame.width
            : primaryFrame.height
        let minAlong: CGFloat = Settings.shared.mode == .dock ? 110 : 180
        let minCross: CGFloat = 44
        let maxCross: CGFloat = 220

        var frame = dragStartFrame

        switch activeHandle {
        case .lengthStart, .lengthEnd:
            if Settings.shared.mode == .dock {
                // Dock 长度始终由图标数决定；拖拽两端调整图标间距，宽度仍随图标数伸缩。
                let delta = horizontal ? dx : dy
                let direction: CGFloat = activeHandle == .lengthStart ? -1 : 1
                let slots = CGFloat(max(items.count - 1, 1))
                Settings.shared.dockSpacing = Double(dragStartSpacing + direction * delta / slots)
                onPreferredLengthChange?(staticDesiredLength)
                needsDisplay = true
                return
            }
            if activeHandle == .lengthStart {
                if horizontal {
                    let width = min(max(dragStartFrame.width - dx, minAlong), screenLength)
                    frame.origin.x = dragStartFrame.maxX - width
                    frame.size.width = width
                } else {
                    let height = min(max(dragStartFrame.height + dy, minAlong), screenLength)
                    frame.size.height = height
                }
            } else {
                if horizontal {
                    frame.size.width = min(max(dragStartFrame.width + dx, minAlong), screenLength)
                } else {
                    let height = min(max(dragStartFrame.height - dy, minAlong), screenLength)
                    frame.origin.y = dragStartFrame.maxY - height
                    frame.size.height = height
                }
            }
        case .thickness:
            if Settings.shared.mode == .dock {
                // Dock 形态：拖的是背景厚度（正常图标 + 留白），窗口高度随之自动重排
                let delta: CGFloat
                if horizontal {
                    delta = dy
                } else if Settings.shared.edge == .left {
                    delta = dx
                } else {
                    delta = -dx
                }
                Settings.shared.dockThickness = Double(dragStartThickness + delta)
                onGeometryChange?()
                needsDisplay = true
                return
            }
            if horizontal {
                frame.size.height = min(max(dragStartFrame.height + dy, minCross), maxCross)
            } else if Settings.shared.edge == .left {
                frame.size.width = min(max(dragStartFrame.width + dx, minCross), maxCross)
            } else {
                let width = min(max(dragStartFrame.width - dx, minCross), maxCross)
                frame.origin.x = dragStartFrame.maxX - width
                frame.size.width = width
            }
        case .none:
            return
        }

        window.setFrame(frame, display: true)

        let along = horizontal ? frame.width : frame.height
        let cross = horizontal ? frame.height : frame.width
        if Settings.shared.mode == .dock {
            Settings.shared.dockThickness = Double(cross)
        } else {
            Settings.shared.panelLengthRatio = Double(along / max(screenLength, 1))
            Settings.shared.panelThickness = Double(cross)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if activeHandle != .none {
            activeHandle = .none
            isResizing = false
            updateCursor(for: hoveredHandle)
            return
        }

        if draggingIndex != nil {
            endReorder()
            return
        }

        guard let pressed = pressedIndex else { return }
        pressedIndex = nil
        // 松手时仍停在原图标上才算点击，拖出去再松开则什么也不做
        let point = convert(event.locationInWindow, from: nil)
        guard itemIndex(at: point) == pressed else { return }
        performClick(at: pressed)
    }

    // MARK: - Reordering

    /// 应用图标拖动排序：超过阈值才进入排序状态，特殊项（面板/下载/废纸篓）不参与。
    private func performReorderDrag(with event: NSEvent) {
        reorderDrag(to: convert(event.locationInWindow, from: nil))
    }

    /// 拖动排序的核心：按位移进入拖动状态，再按鼠标位置调整插入点。
    private func reorderDrag(to point: NSPoint) {
        guard let pressed = pressedIndex, pressed < items.count else { return }

        if draggingIndex == nil {
            guard hypot(point.x - pressPoint.x, point.y - pressPoint.y) > reorderThreshold,
                  items[pressed].kind == .app else { return }
            draggingIndex = pressed
            dragPoint = point
            hoveredIndex = nil
            updateTooltip()
            NSCursor.closedHand.set()
        }

        dragPoint = point
        updateReorderTarget(to: point)
        needsDisplay = true
    }

    /// 按鼠标当前位置决定插入位置。只统计「图标中心」被越过的次数，
    /// 天然带一点回滞，不会在临界点上反复抖动。
    private func updateReorderTarget(to point: NSPoint) {
        guard let current = draggingIndex else { return }
        let appCount = items.firstIndex { $0.isSpecial } ?? items.count
        let rects = currentRects()
        guard appCount > 1, rects.count == items.count else { return }

        let horizontal = Settings.shared.edge == .bottom
        let axis = horizontal ? point.x : point.y

        var target = 0
        for index in 0..<appCount where index != current {
            let cell = rects[index]
            let center = horizontal ? cell.midX : cell.midY
            if axis > center { target += 1 }
        }
        target = min(target, appCount - 1)
        guard target != current else { return }

        // 一次赋值完成交换：items 的 didSet 会在拖动期间保留当前放大状态
        var updated = items
        let item = updated.remove(at: current)
        updated.insert(item, at: target)
        draggingIndex = target
        items = updated
    }

    private func endReorder() {
        let paths: [String] = items.compactMap {
            guard $0.kind == .app else { return nil }
            return $0.bundleURL?.standardizedFileURL.path
        }
        draggingIndex = nil
        dragPoint = nil
        pressedIndex = nil
        if !paths.isEmpty { Settings.shared.commitAppOrder(paths) }
        updateCursor(for: hoveredHandle)
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = itemIndex(at: point), index < items.count else { return }
        // 菜单弹出期间清掉名称提示与缩略图，避免浮层压在菜单上。
        clearPreview()
        tooltipPanel.orderOut(nil)

        let menu = DockContextMenu.shared.menu(
            for: items[index],
            modifiers: event.modifierFlags
        )
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}
