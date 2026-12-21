import Foundation

nonisolated enum PowerHelperManagement {
    static let executableName = "CodexBarPowerHelperManager"
    #if DEBUG
        static let bundleName = "CodexBar Power Helper Debug.app"
        static let bundleIdentifier = "app.zabrian.codexbar.helper.power.manager.debug"
    #else
        static let bundleName = "CodexBar Power Helper.app"
        static let bundleIdentifier = "app.zabrian.codexbar.helper.power.manager"
    #endif

    enum Command: String, Sendable {
        case status
        case register
        case unregister
    }

    /// 管理进程把这份 JSON 写到标准输出, 主 App 按系统原始值还原服务状态和错误
    struct Reply: Codable, Sendable {
        let status: Int
        let errorDomain: String?
        let errorCode: Int?
    }

    static func bundleURL(in appURL: URL) -> URL {
        appURL.appending(path: "Contents/Helpers/\(bundleName)")
    }
}
