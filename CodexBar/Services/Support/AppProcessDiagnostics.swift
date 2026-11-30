import Foundation
import os

/// 未捕获的 ObjC 异常会立即写日志, 其他非正常退出只能在下次启动时从退出标记发现
nonisolated enum AppProcessDiagnostics {
    static func install(defaults: UserDefaults = .standard) {
        // 首次启动没有退出标记, 只有上次留下 false 才记一条 notice
        // 强制退出和崩溃都会留下 false, 日志无法区分两者
        if let didExitCleanly = defaults.object(forKey: didExitCleanlyKey) as? Bool,
           !didExitCleanly {
            AppLog.app.notice("App 上次非正常退出: reason=unknown")
        }
        defaults.set(false, forKey: didExitCleanlyKey)

        // Swift 的 fatalError 和越界会触发 trap, 不会进入 ObjC 异常处理器
        NSSetUncaughtExceptionHandler { exception in
            let name = exception.name.rawValue
            let reason = exception.reason ?? "-"
            let details = LogFields.joined(
                "name=\(name)",
                "reason=\(reason)"
            )
            AppLog.app.error("未捕获异常: \(details, privacy: .public)")
        }
    }

    static func recordCleanExit(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: didExitCleanlyKey)
    }

    private static let didExitCleanlyKey = "Diagnostics.didExitCleanly"
}
