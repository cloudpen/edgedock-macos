import SwiftUI
import AppKit

/// 「关于 EdgeDock」窗口：功能简介与署名。
/// 色调沿用莫兰迪灰绿与宣纸米色，避免高饱和。
struct AboutView: View {

    private let ink = Color(nsColor: NSColor(calibratedRed: 0.22, green: 0.24, blue: 0.23, alpha: 1))
    private let muted = Color(nsColor: NSColor(calibratedRed: 0.42, green: 0.44, blue: 0.42, alpha: 1))
    private let moss = Color(nsColor: NSColor(calibratedRed: 0.42, green: 0.47, blue: 0.40, alpha: 1))
    private let paper = Color(nsColor: NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.92, alpha: 1))

    var body: some View {
        VStack(alignment: .center, spacing: 0) {
            Image(nsImage: AppIconProvider.image)
                .resizable()
                .frame(width: 76, height: 76)

            Text("EdgeDock")
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(ink)
                .padding(.top, 10)

            Text("边缘 Dock · 版本 1.0")
                .font(.system(size: 11))
                .foregroundColor(muted)
                .padding(.top, 2)

            Rectangle()
                .fill(moss.opacity(0.35))
                .frame(height: 1)
                .padding(.horizontal, 28)
                .padding(.vertical, 16)

            VStack(alignment: .leading, spacing: 9) {
                feature("贴边停靠", "左、右、下三边可选，Dock 与面板两种形态。")
                feature("应用管理", "固定与隐藏应用、图标排序、消息角标、窗口缩略图。")
                feature("快捷操作", "原生 Dock 同款右键菜单、播放控制、文件拖入废纸篓。")
                feature("系统协同", "可隐藏原生 Dock，并可接管 Cmd+Tab 切换，全屏下同样可用。")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 30)

            Spacer().frame(height: 18)

            Text("大麦先生 作品")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(moss)

            Text("为顺手而做，为好用而留")
                .font(.system(size: 10))
                .foregroundColor(muted)
                .padding(.top, 4)
        }
        .padding(.top, 24)
        .padding(.bottom, 22)
        .frame(width: 360)
        .background(paper)
    }

    private func feature(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(moss)
                .frame(width: 54, alignment: .leading)
            Text(detail)
                .font(.system(size: 11))
                .foregroundColor(ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 从应用包里取图标，取不到时用程序化绘制的占位。
private enum AppIconProvider {
    static var image: NSImage {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            icon.size = NSSize(width: 76, height: 76)
            return icon
        }
        let image = NSImage(size: NSSize(width: 76, height: 76))
        image.lockFocus()
        let rect = NSRect(x: 6, y: 6, width: 64, height: 64)
        let path = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
        NSColor(calibratedRed: 0.42, green: 0.47, blue: 0.40, alpha: 1).setFill()
        path.fill()
        image.unlockFocus()
        return image
    }
}

/// 单例关于窗口，点菜单栏「关于 EdgeDock」开合。
final class AboutWindowController: NSWindowController {

    static let shared = AboutWindowController()

    private init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "关于 EdgeDock"
        panel.isReleasedWhenClosed = false
        panel.center()
        super.init(window: panel)

        let hosting = NSHostingView(rootView: AboutView())
        hosting.frame = NSRect(origin: .zero, size: panel.contentLayoutRect.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        panel.center()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func toggle() {
        guard let window else { return }
        if window.isVisible {
            window.orderOut(nil)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
