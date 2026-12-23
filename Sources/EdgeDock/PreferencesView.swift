import SwiftUI
import AppKit

/// 菜单栏图标点开的设置面板。
struct PreferencesView: View {

    @ObservedObject var store: PreferencesStore

    private var snapshot: PreferencesSnapshot { store.snapshot }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    placementSection
                    behaviorSection
                    appearanceSection
                    itemsSection
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 14)
            }

            Divider()

            footer
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - 位置与形态

    private var placementSection: some View {
        SectionCard("位置与形态") {
            field("边缘位置") {
                Picker("", selection: edgeBinding) {
                    Text("居左").tag(Settings.Edge.left)
                    Text("靠下").tag(Settings.Edge.bottom)
                    Text("居右").tag(Settings.Edge.right)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            field("显示形态") {
                Picker("", selection: modeBinding) {
                    Text("Dock 形态").tag(Settings.Mode.dock)
                    Text("面板形态").tag(Settings.Mode.panel)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            field("图标对齐（面板形态）") {
                Picker("", selection: alignmentBinding) {
                    Text("居左 / 上").tag(Settings.Alignment.leading)
                    Text("居中").tag(Settings.Alignment.center)
                    Text("居右 / 下").tag(Settings.Alignment.trailing)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
        }
    }

    // MARK: - 行为

    private var behaviorSection: some View {
        SectionCard("行为") {
            toggleRow("开机启动", isOn: launchAtLoginBinding)
            hint("登录 Mac 后自动运行 EdgeDock，可在「系统设置 → 通用 → 登录项与扩展」中管理。")

            Divider().padding(.vertical, 2)

            if let loginItemError = store.loginItemError {
                HStack(spacing: 8) {
                    Text(loginItemError)
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                    Button("重试") { store.loginItemError = nil; store.refresh() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                }
                .padding(.leading, 1)
            }

            toggleRow("自动隐藏", isOn: autoHideBinding)
            toggleRow("最大化时避开面板", isOn: avoidMaximizedBinding)
            toggleRow("悬停显示窗口缩略图", isOn: showPreviewsBinding)
            toggleRow("显示消息数量角标", isOn: showBadgesBinding)
            toggleRow("悬停显示播放控制按钮", isOn: showMediaControlsBinding)

            Divider().padding(.vertical, 2)

            toggleRow("隐藏原生 Dock", isOn: hideSystemDockBinding)
            hint("常隐且贴边不唤出，全屏同样有效；Dock 保持你设定的位置，退出时还原。")

            toggleRow("接管 Cmd+Tab 切换", isOn: useAppSwitcherBinding)
            hint("Tab 切应用、Shift+Tab 反向、Command+` 切窗口；松手确认，Esc 取消，全屏可用。")

            toggleRow("标题栏窗口动画", isOn: windowAnimationBinding)
            hint("红黄绿按钮与 Cmd+W/Q/M：消失用 Vacuum 吸入动画，从 Dock 恢复时用 Glint 流光。需屏幕录制权限。")

            toggleRow("最小化改为隐藏", isOn: minimizeToHideBinding)
            hint("关闭窗口动画时生效：点黄灯直接隐藏应用（同 Command+H），不播放缩回 Dock 的动画。")

            if (snapshot.showWindowPreviews || snapshot.windowAnimation) && !snapshot.screenCaptureAllowed {
                HStack(spacing: 8) {
                    Text("窗口缩略图与标题栏动画需要「屏幕录制」权限，授权后生效")
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                    Button("去授权") { PreferencesStore.requestScreenRecording() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                }
                .padding(.leading, 1)
            }

            if !snapshot.accessibilityTrusted {
                HStack(spacing: 8) {
                    Text("尚未获得「辅助功能」权限，窗口避让、Cmd+Tab 接管与最小化改隐藏暂不可用")
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                    Button("去授权") { PreferencesStore.requestAccessibility() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                }
                .padding(.leading, 1)
            }
        }
    }

    // MARK: - 外观

    private var appearanceSection: some View {
        SectionCard("外观") {
            field("Dock 放大效果") {
                HStack(spacing: 10) {
                    Slider(value: magnificationBinding, in: 1.0...2.5)
                    Text(String(format: "%.2f×", snapshot.magnification))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }
            field("背景不透明度") {
                HStack(spacing: 10) {
                    Slider(value: opacityBinding, in: 0...1)
                    Text("\(Int((snapshot.backgroundOpacity * 100).rounded()))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }
        }
    }

    // MARK: - 显示项目

    private var itemsSection: some View {
        SectionCard("显示项目") {
            toggleRow("显示访达图标", isOn: showFinderBinding)

            Divider().padding(.vertical, 2)

            HStack(spacing: 6) {
                Text("固定应用")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
                Menu {
                    let addable = store.addableApplications()
                    if addable.isEmpty {
                        Text("没有可添加的应用")
                    } else {
                        ForEach(addable) { app in
                            Button(app.name) { Settings.shared.showApp(app.path) }
                        }
                    }
                } label: {
                    Label("添加", systemImage: "plus")
                        .font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            if snapshot.fixedApps.isEmpty {
                Text("尚未固定任何应用")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 2)
            } else {
                VStack(spacing: 4) {
                    ForEach(snapshot.fixedApps) { app in
                        appRow(app, actionTitle: nil) {
                            Settings.shared.removeFixed(app.path)
                        }
                    }
                }
            }

            if !snapshot.hiddenApps.isEmpty {
                Divider().padding(.vertical, 2)
                Text("已从工具移除")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                VStack(spacing: 4) {
                    ForEach(snapshot.hiddenApps) { app in
                        appRow(app, actionTitle: "恢复") {
                            Settings.shared.showApp(app.path)
                        }
                    }
                }
            }
        }
    }

    /// 一行应用：图标、名称、右侧动作按钮。
    private func appRow(
        _ app: AppEntry,
        actionTitle: String?,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: app.icon)
                .resizable()
                .frame(width: 18, height: 18)
            Text(app.name)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .buttonStyle(.link)
                    .font(.system(size: 11))
            } else {
                Button(action: action) {
                    Image(systemName: "minus.circle")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help("取消固定（应用运行时仍会显示）")
            }
        }
        .frame(height: 22)
    }

    // MARK: - 底部操作

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button("恢复默认尺寸") { Settings.shared.resetSizes() }
                Button("恢复图标顺序") { Settings.shared.resetAppOrder() }
                Spacer()
                Button("退出 EdgeDock") { NSApp.terminate(nil) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Text("EdgeDock 1.0 · 设置即时生效")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Bindings

    private var edgeBinding: Binding<Settings.Edge> {
        Binding(get: { snapshot.edge }, set: { Settings.shared.edge = $0 })
    }

    private var modeBinding: Binding<Settings.Mode> {
        Binding(get: { snapshot.mode }, set: { Settings.shared.mode = $0 })
    }

    private var alignmentBinding: Binding<Settings.Alignment> {
        Binding(get: { snapshot.alignment }, set: { Settings.shared.panelAlignment = $0 })
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { snapshot.launchAtLogin },
            set: { enabled in
                do {
                    try LoginItemController.setEnabled(enabled)
                    store.loginItemError = nil
                } catch {
                    store.loginItemError = "开机启动设置失败：\(error.localizedDescription)"
                }
                // 以系统实际状态为准回读，避免开关显示与真实登录项不一致。
                store.refresh()
            }
        )
    }

    private var autoHideBinding: Binding<Bool> {
        Binding(get: { snapshot.autoHide }, set: { Settings.shared.autoHide = $0 })
    }

    private var avoidMaximizedBinding: Binding<Bool> {
        Binding(get: { snapshot.avoidMaximized }, set: { Settings.shared.avoidMaximized = $0 })
    }

    private var magnificationBinding: Binding<Double> {
        Binding(get: { snapshot.magnification }, set: { Settings.shared.magnification = $0 })
    }

    private var opacityBinding: Binding<Double> {
        Binding(get: { snapshot.backgroundOpacity }, set: { Settings.shared.backgroundOpacity = $0 })
    }

    private var showFinderBinding: Binding<Bool> {
        Binding(get: { snapshot.showFinder }, set: { Settings.shared.showFinder = $0 })
    }

    private var showPreviewsBinding: Binding<Bool> {
        Binding(get: { snapshot.showWindowPreviews }, set: { Settings.shared.showWindowPreviews = $0 })
    }

    private var showBadgesBinding: Binding<Bool> {
        Binding(get: { snapshot.showBadges }, set: { Settings.shared.showBadges = $0 })
    }

    private var showMediaControlsBinding: Binding<Bool> {
        Binding(get: { snapshot.showMediaControls }, set: { Settings.shared.showMediaControls = $0 })
    }

    private var hideSystemDockBinding: Binding<Bool> {
        Binding(get: { snapshot.hideSystemDock }, set: {
            Settings.shared.hideSystemDock = $0
            SystemDockController.shared.sync(enabled: $0)
        })
    }

    private var useAppSwitcherBinding: Binding<Bool> {
        Binding(get: { snapshot.useAppSwitcher }, set: { enabled in
            Settings.shared.useAppSwitcher = enabled
            if enabled && !AXIsProcessTrusted() {
                // 接管依赖辅助功能权限：开启时主动弹一次系统授权请求。
                PreferencesStore.requestAccessibility()
            }
            AppSwitcherController.shared.sync(enabled: enabled)
        })
    }

    private var windowAnimationBinding: Binding<Bool> {
        Binding(get: { snapshot.windowAnimation }, set: { enabled in
            Settings.shared.windowAnimation = enabled
            if enabled {
                if !AXIsProcessTrusted() { PreferencesStore.requestAccessibility() }
                if !snapshot.screenCaptureAllowed { PreferencesStore.requestScreenRecording() }
            }
            WindowAnimationController.syncHandlers()
        })
    }

    private var minimizeToHideBinding: Binding<Bool> {
        Binding(get: { snapshot.minimizeToHide }, set: { enabled in
            Settings.shared.minimizeToHide = enabled
            if enabled && !AXIsProcessTrusted() {
                PreferencesStore.requestAccessibility()
            }
            WindowAnimationController.syncHandlers()
        })
    }

    // MARK: - 小组件

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private func field<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12))
            content()
        }
    }

    /// 开关下方的一行浅色说明，紧跟其所属开关。
    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .padding(.leading, 1)
            .padding(.top, -4)
    }
}

/// 带标题的卡片容器，统一面板内的分组观感。
private struct SectionCard<Content: View>: View {

    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
            )
        }
    }
}
