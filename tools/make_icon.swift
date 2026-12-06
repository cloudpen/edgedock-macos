import AppKit

// EdgeDock 应用图标：1024×1024，石墨蓝底 + 贴边面板带 + 三枚图标方块
let size: CGFloat = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size),
    pixelsHigh: Int(size),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!
rep.size = NSSize(width: size, height: size)

let context = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
context.imageInterpolation = .high

// MARK: - 圆角方形（超椭圆，接近 macOS 图标轮廓）
let inset: CGFloat = 100
let side = size - inset * 2
let center = NSPoint(x: size / 2, y: size / 2)
let a = side / 2
let n: CGFloat = 5.0

let squircle = NSBezierPath()
let step: CGFloat = 0.4
var first = true
var angle: CGFloat = 0
while angle <= 360 {
    let rad = angle * .pi / 180
    let cosV = cos(rad)
    let sinV = sin(rad)
    let x = center.x + a * pow(abs(cosV), 2 / n) * (cosV < 0 ? -1 : 1)
    let y = center.y + a * pow(abs(sinV), 2 / n) * (sinV < 0 ? -1 : 1)
    let point = NSPoint(x: x, y: y)
    if first {
        squircle.move(to: point)
        first = false
    } else {
        squircle.line(to: point)
    }
    angle += step
}
squircle.close()

// MARK: - 底色渐变
squircle.addClip()
let base = NSGradient(colors: [
    NSColor(srgbRed: 0.30, green: 0.35, blue: 0.41, alpha: 1),
    NSColor(srgbRed: 0.16, green: 0.19, blue: 0.23, alpha: 1),
    NSColor(srgbRed: 0.10, green: 0.12, blue: 0.15, alpha: 1)
])!
base.draw(in: squircle, angle: -75)

// 顶部柔光（线性，避免出现弧线边界）
let glow = NSGradient(colors: [
    NSColor(white: 1, alpha: 0.14),
    NSColor(white: 1, alpha: 0.05),
    NSColor(white: 1, alpha: 0)
])!
glow.draw(in: NSRect(x: inset, y: inset, width: side, height: side), angle: -90)

// MARK: - 贴边面板带
let bandTop: CGFloat = 330
let bandRect = NSRect(x: inset, y: inset, width: side, height: bandTop - inset)
let bandGradient = NSGradient(colors: [
    NSColor(white: 1, alpha: 0.07),
    NSColor(white: 1, alpha: 0.21)
])!
bandGradient.draw(in: bandRect, angle: -90)

// 面板带上方的暗部，让面板与"桌面"分开层次
let bandShadow = NSGradient(colors: [
    NSColor(white: 0, alpha: 0),
    NSColor(white: 0, alpha: 0.22)
])!
bandShadow.draw(in: NSRect(x: inset, y: bandTop, width: side, height: 56), angle: -90)

// 面板带上沿高光
let hairline = NSBezierPath()
hairline.lineWidth = 3
NSColor(white: 1, alpha: 0.34).setStroke()
hairline.move(to: NSPoint(x: inset, y: bandTop))
hairline.line(to: NSPoint(x: inset + side, y: bandTop))
hairline.stroke()

// 带上方的柔和过渡，暗示“屏幕边缘”
let bandGlow = NSGradient(colors: [
    NSColor(white: 1, alpha: 0.07),
    NSColor(white: 1, alpha: 0)
])!
bandGlow.draw(in: NSRect(x: inset, y: bandTop, width: side, height: 90), angle: 90)

// MARK: - 三枚图标方块（中间一枚略大，呼应 Dock 的放大效果）
let sideTile: CGFloat = 104
let midTile: CGFloat = 132
let tileGap: CGFloat = 34
let tileY = inset + 56
var tileX = center.x - (sideTile * 2 + midTile + tileGap * 2) / 2

let tileColors: [NSColor] = [
    NSColor(srgbRed: 0.90, green: 0.84, blue: 0.73, alpha: 1.00),
    NSColor(srgbRed: 0.95, green: 0.90, blue: 0.80, alpha: 1.00),
    NSColor(srgbRed: 0.80, green: 0.76, blue: 0.68, alpha: 1.00)
]

for (index, color) in tileColors.enumerated() {
    let tileSide = index == 1 ? midTile : sideTile
    let rect = NSRect(x: tileX, y: tileY, width: tileSide, height: tileSide)
    let tile = NSBezierPath(roundedRect: rect, xRadius: index == 1 ? 34 : 28, yRadius: index == 1 ? 34 : 28)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor(white: 0, alpha: 0.28)
    shadow.shadowBlurRadius = 14
    shadow.shadowOffset = NSSize(width: 0, height: -5)
    shadow.set()
    color.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()

    color.setFill()
    tile.fill()

    NSColor(white: 1, alpha: 0.40).setStroke()
    tile.lineWidth = 2
    tile.stroke()

    tileX += tileSide + tileGap
}

// MARK: - 内描边
NSGraphicsContext.restoreGraphicsState()
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
let rim = NSBezierPath()
let rimInset: CGFloat = 2
let rimSide = side - rimInset * 2
let rimA = rimSide / 2
let rimCenter = NSPoint(x: size / 2, y: size / 2)
angle = 0
first = true
while angle <= 360 {
    let rad = angle * .pi / 180
    let cosV = cos(rad)
    let sinV = sin(rad)
    let x = rimCenter.x + rimA * pow(abs(cosV), 2 / n) * (cosV < 0 ? -1 : 1)
    let y = rimCenter.y + rimA * pow(abs(sinV), 2 / n) * (sinV < 0 ? -1 : 1)
    let point = NSPoint(x: x, y: y)
    if first {
        rim.move(to: point)
        first = false
    } else {
        rim.line(to: point)
    }
    angle += step
}
rim.close()
rim.lineWidth = 4
NSColor(white: 1, alpha: 0.10).setStroke()
rim.stroke()
NSGraphicsContext.restoreGraphicsState()

// MARK: - 输出
let png = rep.representation(using: .png, properties: [:])!
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
try! png.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
