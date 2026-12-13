import Darwin
import os
import SwiftUI

@main
nonisolated enum CodexBarMain {
    static func main() {
        // 每个 MCP 客户端都可以启动转发进程, 只有菜单栏 App 需要实例锁
        if CommandLine.arguments.dropFirst().elementsEqual(["--mcp"]) {
            exit(BridgeStdio.run())
        }
        do {
            // 在 SwiftUI 创建 CodexBarLifecycle 前互斥, 避免重复实例初始化服务
            guard let descriptor = try JSONFileStorage.acquireLock(
                at: AppStoragePaths().lockURL(.appInstance), nonblocking: true
            ) else { return }
            defer { JSONFileStorage.releaseLock(descriptor) }

            // 当前入口在主线程同步执行, 先开启日志保护再进入 SwiftUI 的启动流程
            BridgeLogPrivacy.shared.beginRestoration()
            MainActor.assumeIsolated {
                CodexBarApp.main()
            }
        } catch {
            AppLog.app.error("App 实例锁获取失败")
            exit(EXIT_FAILURE)
        }
    }
}
