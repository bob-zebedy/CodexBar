import Foundation

/// 账户通知只触发重新读取, 不将不完整的推送载荷合并进账户快照
nonisolated enum AccountChange: Sendable {
    case account
    case rateLimits

    init?(method: String) {
        switch method {
        case "account/updated": self = .account
        case "account/rateLimits/updated": self = .rateLimits
        default: return nil
        }
    }

    func merging(_ other: Self?) -> Self {
        self == .account || other == .account ? .account : .rateLimits
    }
}

/// 账户会话处理响应和重试, 通过 AppServerSession 收发消息并记录日志
final nonisolated class AccountSession {
    private let transport: AppServerSession
    private let timeout: TimeInterval
    private let pendingChanges: PendingChanges
    private var unsupportedMethods: Set<String> = []

    var isOpen: Bool {
        transport.isOpen
    }

    init(socketURL: URL, timeout: TimeInterval = 20, logStorage: AppServerLogStore?) throws {
        let pendingChanges = PendingChanges()
        transport = try AppServerSession(
            socketURL: socketURL, retainsNotifications: false, observeNotification: pendingChanges.record,
            logStorage: logStorage, connectionName: "account"
        )
        self.pendingChanges = pendingChanges
        self.timeout = timeout
    }

    func initializeAccount() throws -> (version: String, account: AccountReadResponse) {
        let version = try transport.initialize(
            clientName: "codex_bar_account", minimumVersion: CodexVersionReader.minimumAppServerVersion, timeout: timeout, title: "CodexBar"
        )
        let account = try perform(AccountRequests.account(refreshToken: false))
        return (version, account)
    }

    /// 与请求共用所属 actor, 空闲读取不会与响应读取并发
    func pollChanges() throws -> AccountChange? {
        defer { pendingChanges.value = nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(50))
        for _ in 0 ..< 32 {
            guard ContinuousClock.now < deadline, try transport.nextEvent() != nil else { break }
        }
        return pendingChanges.value
    }

    func close() {
        transport.close()
        pendingChanges.value = nil
    }

    func closeImmediately() {
        transport.closeImmediately()
        pendingChanges.value = nil
    }

    func perform<Response>(_ request: AppServerRequest<Response>) throws -> Response {
        guard !unsupportedMethods.contains(request.method) else {
            throw AppServerError.unsupportedMethod
        }

        // 允许重试的请求遇到临时服务端错误时再试一次, 传输错误交给上层重连
        do {
            return try performRequestRememberingUnsupported(request)
        } catch let error as AppServerError where error.isRetriableServerError && AppServerRPC.permitsRetry(request.method) {
            return try performRequestRememberingUnsupported(request)
        }
    }

    private func performRequestRememberingUnsupported<Response>(
        _ request: AppServerRequest<Response>
    ) throws -> Response {
        do {
            return try transport.request(request.method, params: request.params, timeout: request.timeout ?? timeout)
        } catch let error as AppServerError {
            if error.isUnsupportedMethod {
                unsupportedMethods.insert(request.method)
            }
            throw error
        }
    }

    private final class PendingChanges {
        var value: AccountChange?

        func record(_ method: String) {
            if let change = AccountChange(method: method) {
                value = change.merging(value)
            }
        }
    }
}
