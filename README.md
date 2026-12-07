# EdgeDock · 边缘 Dock

一款运行于 macOS 的贴边 Dock 替代工具。它将应用栏收拢到屏幕左、右或下边缘，把 Dock 的形态与启动台的应用面板整合到同一套交互里，并针对全屏、多显示器、系统媒体等场景做了专门处理。

> 大麦先生 作品 · 为顺手而做，为好用而留。

## 功能

**贴边停靠**
- 可停靠屏幕左侧、右侧或下方，支持 Dock 条与图标面板两种形态
- 鼠标贴边滑出，离开自动收起；全屏时主动让位，不留残线，退出后即时恢复
- 固定显示于主屏，不随鼠标漂移到外接显示器
- 可隐藏原生 Dock，与 EdgeDock 保持同侧，最小化动画方向一致

**应用管理**
- 运行中应用、常驻应用、下载目录与废纸篓统一收纳
- 拖拽排序、固定与移除；右键菜单与系统程序坞一致（显示简介、在访达中显示、登录时打开、退出等）
- 右键可调用应用贡献到原生 Dock 的动态菜单，如 Skim 的最近文件、WPS 的最近文档与选项等
- 自建应用面板，收录全部应用（含菜单栏工具）与中文本地化名称，可右键将多个应用归入程序文件夹，仿 macOS 启动台
- 应用面板顶部检索框：输入中文名、全拼、拼音首字母（如 `wx` 命中「微信」）或英文名均可实时过滤
- 点击图标带左右摇摆反馈

**快捷操作**
- 接管系统 Cmd+Tab 应用切换与 Cmd+\` 窗口切换，支持全屏，界面沿用 EdgeDock 风格
- **标题栏窗口动画**（设置中可开关）：点击红/黄/绿按钮或 Cmd+W/Q/M 时，先截取窗口最后一帧，用 GPU 播放 **Vacuum 吸入动画**；从 Dock 恢复显示时播放 **Glint 流光动画**。动画基于 Exit 项目的 shader，需屏幕录制权限
- 「最小化改为隐藏」（关闭窗口动画时生效）：点窗口黄灯直接隐藏整个应用（同 Command+H），不播放缩回 Dock 的动画
- 实时读取「正在播放」：切歌瞬间同步封面与曲名，内置播放控制
- 下载目录文件堆叠、应用窗口预览、消息角标

**系统协同**
- 应用窗口压住 Dock 时自动让位，支持多显示器与主屏坐标换算
- 权限未授予时自动保持系统原生行为，不干扰正常使用

## 环境与构建

需要 macOS 14 及以上（窗口动画依赖 ScreenCaptureKit）、Swift 5.9 及以上（Xcode 命令行工具）。

```bash
# 构建并打包为 EdgeDock.app
./build.sh

# 构建产物
open EdgeDock.app
```

`build.sh` 会编译主程序、媒体适配器（dylib）与窗口动画 shader，写入 bundle 元数据，并用固定代码签名证书签名。首次运行请在「系统设置 → 隐私与安全性 → 辅助功能」中为 EdgeDock 授权：窗口避让、消息角标、动态右键菜单、Cmd+Tab 接管、最小化改隐藏与标题栏按钮动画均依赖该权限。标题栏动画还需在同页勾选「屏幕录制」，用于截取窗口最后一帧；未授权时动画退化为占位卡片，不影响正常的关闭/隐藏动作。

> 签名说明：项目使用自签名的固定证书（`EdgeDock Signing`），授权绑定的是证书身份而非二进制哈希。源码更新后重新编译签名，授权依然有效，无需重复勾选。换机时先执行一次 `tools/make-signing-cert.sh` 生成本机证书。

## 项目结构

| 路径 | 说明 |
| --- | --- |
| `Sources/EdgeDock/` | 主程序源码（Swift + AppKit） |
| `Adapter/` | 「正在播放」媒体适配器（Swift dylib + perl 宿主） |
| `Resources/Effects/` | 窗口动画 shader（Vacuum / Glint，改编自 Exit） |
| `tools/make_icon.swift` | 应用图标生成脚本 |
| `tools/make-signing-cert.sh` | 生成本机固定签名证书并导入钥匙串 |
| `build.sh` | 构建与打包脚本 |

## 许可与致谢

EdgeDock 主体仅供个人学习与使用。

标题栏窗口动画所用的 Metal shader（`Resources/Effects/` 下的 `prelude.metal`、`vacuum.metal`、`glint.metal`）改编自 [Exit](https://github.com/kadaliao/exit) 项目。Exit 采用 MIT License，版权归 Kada Liao 所有（Copyright © 2026 Kada Liao）。遵照 MIT 许可的要求，其版权声明与许可全文随本软件一并提供——位于 `Resources/Effects/LICENSE-Exit.txt`，并已打包进 EdgeDock.app。感谢 Kada Liao 将这套窗口动画实现开源。
