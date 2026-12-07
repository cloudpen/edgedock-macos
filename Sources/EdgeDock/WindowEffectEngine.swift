import AppKit
import Metal
import MetalKit
import QuartzCore
import ScreenCaptureKit
import simd

// MARK: - 窗口动画引擎
//
// 基于 Exit (https://github.com/kadaliao/exit, MIT License, Copyright (c) 2026 Kada Liao)
// 的 Metal 渲染思路精简移植：截取窗口最后一帧 → 在全屏透明覆盖层上用 GPU shader 播放动画。
// 仅保留 EdgeDock 需要的两个特效：Vacuum（消失，吸入点击位置）与 Glint（出现，流光扫过）。
// shader 源文件随 app bundle 分发于 Resources/Effects/。

/// 窗口动画类型。
enum WindowEffect: String {
    case vacuum  // 消失：吸入点击位置，旋成一点
    case glint   // 出现：流光扫过 + 边缘强调色发光

    var duration: Double {
        switch self {
        case .vacuum: return 0.75
        case .glint:  return 0.9
        }
    }

    /// 画布在窗口外的留白（point），让吸入/发光不被窗口边界裁掉。
    var padding: CGFloat {
        switch self {
        case .vacuum: return 90
        case .glint:  return 70
        }
    }
}

/// 与 prelude.metal 中 `struct Exit` 内存布局一致（96 字节）。字段顺序不可改。
struct ExitUniforms {
    var win: SIMD4<Float> = .zero
    var accent: SIMD4<Float> = SIMD4(0.35, 0.55, 1.0, 1)
    var size: SIMD2<Float> = .zero
    var cursor: SIMD2<Float> = .zero
    var progress: Float = 0
    var time: Float = 0
    var duration: Float = 1
    var seed: Float = 0
    var scale: Float = 2
    var event: Int32 = 0
    var hasSnapshot: Int32 = 1
    var corner: Float = 20
    var shadow: Float = 0
    private var pad0: Float = 0
    private var pad1: Float = 0
    private var pad2: Float = 0
}

/// Metal 资源与着色器编译。
private final class EffectRenderer {
    static let shared = EffectRenderer()

    let device: MTLDevice
    let queue: MTLCommandQueue
    private var pipelines: [WindowEffect: MTLRenderPipelineState] = [:]
    private var prelude: String = ""
    private let compileLock = NSLock()

    private init() {
        guard let dev = MTLCreateSystemDefaultDevice() else {
            fatalError("Metal 不可用，无法启用窗口动画")
        }
        device = dev
        guard let q = device.makeCommandQueue() else {
            fatalError("Metal 命令队列创建失败")
        }
        queue = q
        precondition(MemoryLayout<ExitUniforms>.stride == 96, "ExitUniforms 布局必须 96 字节")
    }

    /// 从 bundle 读取 prelude 并编译两个特效。失败不影响其他功能，只记录日志。
    func prepare() {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Effects", isDirectory: true),
              let preludeURL = dir.appendingPathComponent("prelude.metal") as URL?,
              let preludeText = try? String(contentsOf: preludeURL, encoding: .utf8) else {
            WindowEffectEngine.log("ERROR: 找不到 Effects/prelude.metal")
            return
        }
        prelude = preludeText
        for effect in [WindowEffect.vacuum, .glint] {
            let name = effect.rawValue
            guard let src = try? String(contentsOf: dir.appendingPathComponent("\(name).metal"), encoding: .utf8) else {
                WindowEffectEngine.log("ERROR: 找不到 \(name).metal")
                continue
            }
            let full = prelude + "\n#line 1 \"\(name).metal\"\n" + src
            do {
                let lib = try device.makeLibrary(source: full, options: MTLCompileOptions())
                guard let vfn = lib.makeFunction(name: "exit_vertex"),
                      let ffn = lib.makeFunction(name: "exit_fragment") else {
                    WindowEffectEngine.log("ERROR: \(name) 缺少入口函数")
                    continue
                }
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vfn
                desc.fragmentFunction = ffn
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                pipelines[effect] = try device.makeRenderPipelineState(descriptor: desc)
                WindowEffectEngine.log("已编译 \(name) shader")
            } catch {
                WindowEffectEngine.log("ERROR: 编译 \(name) 失败: \(error.localizedDescription)")
            }
        }
    }

    func pipeline(for effect: WindowEffect) -> MTLRenderPipelineState? {
        compileLock.lock(); defer { compileLock.unlock() }
        return pipelines[effect]
    }

    var isReady: Bool { !pipelines.isEmpty }

    /// CGImage → 预乘 BGRA 纹理（含 mipmap）。
    func makeTexture(from image: CGImage) -> MTLTexture? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: true)
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let bytesPerRow = w * 4
        var data = [UInt8](repeating: 0, count: bytesPerRow * h)
        let ok = data.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: bytesPerRow)
        if let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cb.commit()
        }
        return tex
    }

    func encode(_ pipeline: MTLRenderPipelineState, uniforms: ExitUniforms, texture: MTLTexture?,
                pass: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) {
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = uniforms
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<ExitUniforms>.stride, index: 0)
        enc.setFragmentTexture(texture, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

/// 一次动画所需的上下文。
struct WindowEffectJob {
    let effect: WindowEffect
    /// 窗口矩形，左上原点全局坐标（AX / CGWindow 系）。
    let frame: CGRect
    /// 窗口截图纹理。nil 时用占位卡片。
    let texture: MTLTexture?
    /// 点击位置，左上原点全局坐标。
    let cursor: CGPoint
    /// 系统强调色。
    let accent: NSColor
    var onFinish: (() -> Void)?
}

/// 播放一次动画的透明覆盖层（可点击穿透、不抢焦点）。
private final class EffectOverlayPanel: NSPanel, MTKViewDelegate {
    private let mtkView: MTKView
    private var job: WindowEffectJob?
    private var pipeline: MTLRenderPipelineState?
    private var uniforms = ExitUniforms()
    private var start: CFTimeInterval = 0
    private var duration: Double = 0.8

    init() {
        mtkView = MTKView(frame: .zero, device: EffectRenderer.shared.device)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .statusBar
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = true
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        mtkView.layer?.isOpaque = false
        (mtkView.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        mtkView.autoResizeDrawable = false
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        mtkView.delegate = self
        contentView = mtkView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    var isBusy: Bool { job != nil }

    func play(_ job: WindowEffectJob) {
        guard let pipeline = EffectRenderer.shared.pipeline(for: job.effect) else { return }
        let winAK = EffectGeometry.toAppKit(job.frame)
        guard let screen = EffectGeometry.screen(for: winAK) else { return }
        let scale = screen.backingScaleFactor

        var canvas = winAK.insetBy(dx: -job.effect.padding, dy: -job.effect.padding)
            .intersection(screen.frame).integral
        guard canvas.width >= 1, canvas.height >= 1 else { return }

        self.job = job
        self.pipeline = pipeline
        duration = max(0.1, job.effect.duration)

        setFrame(canvas, display: false)
        mtkView.frame = CGRect(origin: .zero, size: canvas.size)
        mtkView.drawableSize = CGSize(width: canvas.width * scale, height: canvas.height * scale)
        mtkView.preferredFramesPerSecond = screen.maximumFramesPerSecond

        var u = ExitUniforms()
        u.size = SIMD2(Float(canvas.width * scale), Float(canvas.height * scale))
        u.win = SIMD4(Float((winAK.minX - canvas.minX) * scale),
                      Float((canvas.maxY - winAK.maxY) * scale),
                      Float(winAK.width * scale), Float(winAK.height * scale))
        let cur = EffectGeometry.toAppKit(job.cursor)
        u.cursor = SIMD2(Float((cur.x - canvas.minX) * scale), Float((canvas.maxY - cur.y) * scale))
        u.duration = Float(duration)
        u.seed = Float.random(in: 0..<1)
        u.scale = Float(scale)
        u.event = Int32(job.effect == .glint ? 1 : 2) // OPEN / MINIMIZE
        u.hasSnapshot = job.texture == nil ? 0 : 1
        u.corner = Float(16 * scale)
        if let accent = job.accent.usingColorSpace(.sRGB) {
            u.accent = SIMD4(Float(accent.redComponent), Float(accent.greenComponent), Float(accent.blueComponent), 1)
        }
        uniforms = u

        start = CACurrentMediaTime()
        alphaValue = 1
        orderFrontRegardless()
        mtkView.draw()           // 先画一帧，避免窗口消失瞬间出现空白闪烁
        mtkView.isPaused = false
    }

    func stop() {
        mtkView.isPaused = true
        orderOut(nil)
        let done = job?.onFinish
        job = nil
        pipeline = nil
        done?()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let job, let pipeline else { return }
        let elapsed = CACurrentMediaTime() - start
        let progress = elapsed / duration
        if progress >= 1.0 { stop(); return }
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cb = EffectRenderer.shared.queue.makeCommandBuffer() else { return }
        uniforms.progress = Float(progress)
        uniforms.time = Float(elapsed)
        EffectRenderer.shared.encode(pipeline, uniforms: uniforms, texture: job.texture, pass: pass, commandBuffer: cb)
        cb.present(drawable)
        cb.commit()
    }
}

/// 公共入口：预编译 shader、播放动画。
final class WindowEffectEngine {
    static let shared = WindowEffectEngine()

    private var idlePanels: [EffectOverlayPanel] = []
    private var activePanels: [EffectOverlayPanel] = []
    private var prepared = false

    private init() {}

    /// 是否有屏幕录制权限（截窗口必需）。
    static var hasCapturePermission: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    static func requestCapturePermission() -> Bool { CGRequestScreenCaptureAccess() }

    func prepare() {
        guard !prepared else { return }
        prepared = true
        EffectRenderer.shared.prepare()
        // 预热两个覆盖层，避免首次播放时的窗口服务器开销导致闪一下。
        for _ in 0..<2 {
            let p = EffectOverlayPanel()
            p.setFrame(NSRect(x: -20000, y: -20000, width: 4, height: 4), display: false)
            p.alphaValue = 0
            p.orderFrontRegardless()
            p.orderOut(nil)
            idlePanels.append(p)
        }
    }

    var isReady: Bool { prepared && EffectRenderer.shared.isReady }

    /// 截取指定窗口的当前画面。需要屏幕录制权限；返回 nil 时动画退化为占位卡片。
    func capture(windowID: CGWindowID) async -> CGImage? {
        guard Self.hasCapturePermission else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            var w = filter.contentRect.width * scale
            var h = filter.contentRect.height * scale
            let maxDim: CGFloat = 3600
            if max(w, h) > maxDim { let k = maxDim / max(w, h); w *= k; h *= k }
            guard w >= 8, h >= 8 else { return nil }
            config.width = Int(w)
            config.height = Int(h)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            config.shouldBeOpaque = false
            config.captureResolution = .best
            config.colorSpaceName = CGColorSpace.sRGB
            config.pixelFormat = kCVPixelFormatType_32BGRA
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            Self.log("ERROR: 截屏失败 \(windowID): \(error.localizedDescription)")
            return nil
        }
    }

    /// 把截图转成 GPU 纹理（供事件拦截侧复用）。
    func texture(from image: CGImage) -> MTLTexture? {
        EffectRenderer.shared.makeTexture(from: image)
    }

    /// 播放动画；texture 为 nil 时用占位卡片。返回是否真的开始播放。
    @discardableResult
    func play(_ job: WindowEffectJob) -> Bool {
        guard isReady else { return false }
        let panel = idlePanels.popLast() ?? EffectOverlayPanel()
        activePanels.append(panel)
        var mutable = job
        mutable.onFinish = { [weak self, weak panel] in
            guard let self, let panel else { return }
            self.activePanels.removeAll { $0 === panel }
            if self.idlePanels.count < 4 { self.idlePanels.append(panel) }
            job.onFinish?()
        }
        panel.play(mutable)
        return true
    }

    static func log(_ message: String) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(df.string(from: Date())) \(message)\n"
        let dir = NSHomeDirectory() + "/Library/Logs/EdgeDock"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/window-effect.log"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
            handle.closeFile()
        } else {
            try? line.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

/// 坐标换算：AX / CGWindow 用左上原点，AppKit 用左下原点。
enum EffectGeometry {
    static var primaryHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
    }

    static func toAppKit(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    static func toAppKit(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    static func screen(for appKitRect: CGRect) -> NSScreen? {
        var best: NSScreen?
        var bestArea: CGFloat = 0
        for s in NSScreen.screens {
            let i = s.frame.intersection(appKitRect)
            let area = i.isNull ? 0 : i.width * i.height
            if area > bestArea { bestArea = area; best = s }
        }
        return best ?? NSScreen.main
    }
}
