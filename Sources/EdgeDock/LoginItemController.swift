import Foundation
import ServiceManagement

/// 开机启动（登录项）开关。
///
/// 使用 macOS 13+ 的 SMAppService.mainApp：系统统一管理登录项，
/// 无需辅助功能权限，用户在「系统设置 → 通用 → 登录项与扩展」里也能看到并关闭。
/// 本项目部署目标为 macOS 14，可直接使用。
enum LoginItemController {

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// 设置开机启动，返回是否成功。失败原因通过 NSError 抛给调用方展示。
    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } else {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        }
    }
}
