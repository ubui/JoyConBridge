import Foundation
import ServiceManagement

/// 登录时自启动（macOS 13+ SMAppService）。
/// 要求 app 位于 /Applications 等常规位置；裸可执行文件下调用会抛错，
/// 由调用方捕获后写日志。
enum LoginItem {

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// 已注册但用户尚未在「系统设置 → 登录项」里批准。
    static var needsApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    static func setEnabled(_ on: Bool) throws {
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
