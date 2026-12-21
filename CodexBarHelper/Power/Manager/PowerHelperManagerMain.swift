import Foundation
import ServiceManagement

@main
enum PowerHelperManagerMain {
    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count == 2,
              let command = PowerHelperManagement.Command(rawValue: arguments[1]) else {
            return
        }
        let service = SMAppService.daemon(plistName: CodexBarPowerHelperIPC.daemonPlistName)
        var failure: NSError?
        do {
            switch command {
            case .status:
                break
            case .register:
                try service.register()
            case .unregister:
                try await service.unregister()
            }
        } catch {
            failure = error as NSError
        }
        // 首次注册可能同时返回错误和待批准状态, 主 App 需要两者才能判断是否已登记
        let reply = PowerHelperManagement.Reply(
            status: service.status.rawValue,
            errorDomain: failure?.domain,
            errorCode: failure?.code
        )
        if let data = try? JSONEncoder().encode(reply) {
            FileHandle.standardOutput.write(data)
        }
    }
}
