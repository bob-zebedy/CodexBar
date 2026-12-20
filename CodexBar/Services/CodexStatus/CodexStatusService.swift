import Foundation
import os

/// 额度刷新结果, 请求响应细节保留在交互日志中
nonisolated enum CodexFetchOutcome {
    case data(CodexQuotaSnapshot)
    case notInstalled
    case notLoggedIn
    case authenticationRequired
    case unsupportedVersion(minimum: String)
    case initializationFailed
}

/// 各步结果只用于日志, 成功时合并成一条记录
nonisolated struct CodexFetchTrace {
    enum ConnectionMode: String {
        case reused
        case new
    }

    enum StepResult: String {
        case ok
        case refreshed
        case cached
        case missing
        case skipped
        case failed
    }

    enum FailureStage: String {
        case connect
        case account
        case snapshot
    }

    var connection: ConnectionMode?
    var account: StepResult?
    var rateLimits: StepResult?
    var usage: StepResult?
    var resetCredits: StepResult?
    var failureStage: FailureStage?
    var connectionError: (any Error)?
}

nonisolated struct CodexFetchResult {
    let outcome: CodexFetchOutcome
    let trace: CodexFetchTrace
}

private nonisolated struct CachedSupplementalRead<Value> {
    let value: Value?
    let step: CodexFetchTrace.StepResult

    /// 界面只对沿用缓存的数据显示半透明效果
    var isStale: Bool {
        step == .cached
    }
}

private nonisolated enum SupplementalReadError: Error {
    case accountChanged
}

/// 补充数据只能在同一账户内复用, 切换账户时全部丢弃
private nonisolated struct SupplementalDataCache {
    var account: CodexAccount?
    var rateLimits: AccountRateLimitsResponse?
    var usage: AccountUsageResponse?

    /// 返回值表示是否因账户变化清空了缓存, 供调用方记录日志
    @discardableResult
    mutating func useAccount(_ account: CodexAccount) -> Bool {
        guard self.account != account else { return false }
        let hadCachedAccount = self.account != nil
        self = Self(account: account)
        return hadCachedAccount
    }
}

/// 独立持有账户连接, 与活动监听连接同一个 Codex 后台服务
actor CodexStatusService {
    private var connection: AppServerConnection?
    private var supplementalDataCache = SupplementalDataCache()
    private let socketURL: URL
    private let logStorage: AppServerLogStore?
    private let startup: AppServerStartup?

    init(socketURL: URL = CodexPaths.appServerSocket(), logStorage: AppServerLogStore?, startup: AppServerStartup? = nil) {
        self.socketURL = socketURL
        self.logStorage = logStorage
        self.startup = startup
    }

    // MARK: - 对外入口

    func fetchOutcome() async -> CodexFetchResult {
        var trace = CodexFetchTrace()
        do {
            try await startup?.ensureStarted()
        } catch {
            trace.failureStage = .connect
            trace.connectionError = error
            let outcome: CodexFetchOutcome = if (error as? AppServerStartup.StartupError)?.isMissingInstallation == true {
                .notInstalled
            } else if case let AppServerError.unsupportedVersion(minimum) = error {
                .unsupportedVersion(minimum: minimum)
            } else {
                .initializationFailed
            }
            return CodexFetchResult(outcome: outcome, trace: trace)
        }
        let outcome = resolveOutcome(allowRebuild: true, trace: &trace)
        return CodexFetchResult(outcome: outcome, trace: trace)
    }

    func pollAccountChanges() -> AccountChange? {
        guard let connection, connection.session.isOpen else { return nil }
        do {
            let change = try connection.session.pollChanges()
            if change == .account {
                supplementalDataCache = SupplementalDataCache()
            }
            return change
        } catch {
            teardownConnection()
            // 每次断线触发一次有界重连, 失败后由定时刷新继续重试
            return .account
        }
    }

    func currentConnectionInfo() async -> CodexServerConnectionInfo? {
        guard let connection, connection.session.isOpen else {
            return nil
        }

        return connection.connectionInfo
    }

    /// 只重建当前客户端连接, 不重启 Codex 后台服务
    func reconnect() async throws -> CodexServerConnectionInfo {
        closeAccountSession()
        try await startup?.ensureStarted(trigger: .manual)
        return try ensureConnection().connection.connectionInfo
    }

    func restartDaemon() async throws {
        guard let startup else { throw AppServerStartup.StartupError.unsupportedRestart }
        try await startup.ensureStarted(trigger: .confirmedRestart)
        // 命令失败时原服务可能仍然可用, 成功后才丢弃旧连接和缓存
        closeAccountSession()
    }

    private func closeAccountSession() {
        connection?.session.close()
        connection = nil
        supplementalDataCache = SupplementalDataCache()
    }

    func areTUINotificationsEnabled() async throws -> Bool {
        try ensureConnection().connection.session.perform(AccountRequests.configuration).areTUINotificationsEnabled
    }

    func setTUINotificationsEnabled(_ enabled: Bool) async throws {
        _ = try ensureConnection().connection.session.perform(AccountRequests.setTUINotifications(enabled))
    }

    func readCreditsForAutoReset(budget: AppServerRequestBudget) throws -> AutoResetRead {
        try AppServerRequestBudget.$current.withValue(budget) {
            try withAutoResetConnection { connection in
                try readCreditsForAutoReset(using: connection)
            }
        }
    }

    /// 每次都要指定 creditId, 重试同一张凭证时复用调用方的幂等键
    func consumeResetCredit(
        id creditID: String,
        idempotencyKey: String,
        expectedAccountIdentity: String,
        expirationDate: Date,
        budget: AppServerRequestBudget
    ) throws -> ResetCreditConsumeResult {
        try AppServerRequestBudget.$current.withValue(budget) {
            try consumeResetCreditWithinBudget(id: creditID, idempotencyKey: idempotencyKey, expectedAccountIdentity: expectedAccountIdentity, expirationDate: expirationDate)
        }
    }

    private func consumeResetCreditWithinBudget(
        id creditID: String,
        idempotencyKey: String,
        expectedAccountIdentity: String,
        expirationDate: Date
    ) throws -> ResetCreditConsumeResult {
        let response: ResetCreditConsumeResponse = try withAutoResetConnection { connection in
            let accountResponse = try connection.session.perform(AccountRequests.account(refreshToken: false))
            guard let account = accountResponse.account else {
                throw AppServerError.notLoggedIn
            }
            guard AutoResetIdentity.accountIdentity(for: account) == expectedAccountIdentity else {
                throw AutoResetServiceError.accountChanged
            }

            // 排队或刷新认证都可能耗尽剩余时间, 每次发送前重新检查截止时间
            try AppServerRequestBudget.checkCurrent()
            guard Date() < AutoResetSchedule.cutoff(for: expirationDate) else {
                throw AutoResetServiceError.deadlineReached
            }
            return try connection.session.perform(AccountRequests.consumeCredit(id: creditID, idempotencyKey: idempotencyKey))
        }

        // 兑换结果已经确定, 读不到剩余次数也要返回这次的结果
        // 这里先按协议回读凭证, 控制器随后还会完整刷新额度
        let refreshedRead = try? withAutoResetConnection { try readCreditsForAutoReset(using: $0) }
        return ResetCreditConsumeResult(
            outcome: response.outcome,
            refreshedRead: refreshedRead
        )
    }

    /// 复用的连接发生传输故障时只重连一次
    private func resolveOutcome(
        allowRebuild: Bool,
        trace: inout CodexFetchTrace
    ) -> CodexFetchOutcome {
        let connection: AppServerConnection
        let initialAccountResponse: AccountReadResponse?
        do {
            (connection, initialAccountResponse) = try ensureConnection()
        } catch {
            trace.connectionError = error
            if case AppServerError.authenticationRequired = error {
                trace.failureStage = .account
                return .authenticationRequired
            }
            trace.failureStage = .connect
            if case let AppServerError.unsupportedVersion(minimum) = error {
                return .unsupportedVersion(minimum: minimum)
            }
            return .initializationFailed
        }

        let reused = initialAccountResponse == nil
        trace.connection = reused ? .reused : .new
        do {
            let snapshot = try fetchData(
                using: connection,
                initialAccountResponse: initialAccountResponse,
                trace: &trace
            )
            return .data(snapshot)
        } catch AppServerError.notLoggedIn {
            supplementalDataCache = SupplementalDataCache()
            return .notLoggedIn
        } catch AppServerError.authenticationRequired {
            return .authenticationRequired
        } catch let error as AppServerError where error.isTransportFailure {
            teardownConnection()
            if reused, allowRebuild {
                AppLog.app.notice("codex 连接已失效: reason=transportError")
                return resolveOutcome(allowRebuild: false, trace: &trace)
            }
            trace.connectionError = error
            return .initializationFailed
        } catch {
            return .initializationFailed
        }
    }

    // MARK: - 连接复用与重建

    /// 自动重置遇到传输故障时最多重连一次, 业务错误不触发重连
    /// 每次操作最多刷新一次认证
    private func withAutoResetConnection<Value>(
        _ operation: (AppServerConnection) throws -> Value
    ) throws -> Value {
        var canRebuild = true

        while true {
            try AppServerRequestBudget.checkCurrent()
            let activeConnection = try ensureConnection().connection

            do {
                return try performAutoResetOperation(
                    using: activeConnection,
                    operation: operation
                )
            } catch let error as AppServerError where error.isTransportFailure && canRebuild {
                canRebuild = false
                teardownConnection()
                AppLog.app.notice("自动重置连接已重建: reason=transportError")
            }
        }
    }

    private func performAutoResetOperation<Value>(
        using connection: AppServerConnection,
        operation: (AppServerConnection) throws -> Value
    ) throws -> Value {
        do {
            return try operation(connection)
        } catch let error as AppServerError where error.isAuthenticationRequired {
            if case .notLoggedIn = error {
                throw error
            }
            try AppServerRequestBudget.checkCurrent()
            _ = try Self.refreshAccount(using: connection)

            do {
                return try operation(connection)
            } catch let error as AppServerError where error.isAuthenticationRequired {
                if case .notLoggedIn = error {
                    throw error
                }
                throw AppServerError.authenticationRequired
            }
        }
    }

    /// initialAccountResponse 为空表示复用了连接, 响应里的 account 为空才表示未登录
    private func ensureConnection() throws -> (connection: AppServerConnection, initialAccountResponse: AccountReadResponse?) {
        if let connection, connection.session.isOpen {
            return (connection, nil)
        }
        teardownConnection()
        let (connection, initialAccountResponse) = try Self.openConnection(socketURL: socketURL, logStorage: logStorage)
        self.connection = connection
        return (connection, initialAccountResponse)
    }

    private func teardownConnection() {
        connection?.session.closeImmediately()
        connection = nil
    }

    // MARK: - 数据抓取与缓存

    private func readCreditsForAutoReset(
        using connection: AppServerConnection
    ) throws -> AutoResetRead {
        let accountResponse = try connection.session.perform(AccountRequests.account(refreshToken: false))
        guard let account = accountResponse.account else {
            throw AppServerError.notLoggedIn
        }

        if supplementalDataCache.useAccount(account) {
            AppLog.app.notice("额度缓存已丢弃: reason=accountChanged")
        }

        let rateLimitsResponse = try connection.session.perform(AccountRequests.rateLimits)
        supplementalDataCache.rateLimits = rateLimitsResponse

        let summary = rateLimitsResponse.rateLimitResetCredits
        return AutoResetRead(
            accountIdentity: AutoResetIdentity.accountIdentity(for: account),
            availableCount: summary?.availableCount,
            candidates: summary?.autoResetCandidates
        )
    }

    /// 同一次连接尝试中, 账户, 额度和用量读取共用一次认证刷新机会, 传输故障交给外层重连
    private func fetchData(
        using connection: AppServerConnection,
        initialAccountResponse: AccountReadResponse?,
        trace: inout CodexFetchTrace
    ) throws -> CodexQuotaSnapshot {
        var currentAccountResponse = initialAccountResponse
        var didRefresh = false

        func readWithAuthRefresh<Value>(_ read: () throws -> Value) throws -> Value {
            do {
                return try read()
            } catch let error as AppServerError where error.isAuthenticationRequired {
                guard !didRefresh else { throw AppServerError.authenticationRequired }
                didRefresh = true
                currentAccountResponse = try Self.refreshAccount(using: connection)
                return try read()
            }
        }

        func readSupplemental<Value: Decodable>(
            _ request: AppServerRequest<Value>,
            expectedAccount: CodexAccount,
            cache: inout Value?
        ) throws -> CachedSupplementalRead<Value> {
            // 读取补充数据失败时可以沿用缓存, 认证和传输错误要交给上层处理
            try readWithAuthRefresh {
                guard currentAccountResponse?.account == expectedAccount else { throw SupplementalReadError.accountChanged }
                do {
                    let value = try Self.read(request, using: connection)
                    cache = value
                    return CachedSupplementalRead(value: value, step: .ok)
                } catch let error as AppServerError where error.isUnsupportedMethod {
                    return CachedSupplementalRead(value: nil, step: .skipped)
                } catch let error as AppServerError where error.isAuthenticationRequired || error.isTransportFailure {
                    throw error
                } catch {
                    guard let cachedValue = cache else {
                        return CachedSupplementalRead(value: nil, step: .failed)
                    }
                    return CachedSupplementalRead(value: cachedValue, step: .cached)
                }
            }
        }

        // 新建连接时已读过账户信息, 复用连接才需要再读一次
        trace.failureStage = .account
        if initialAccountResponse == nil {
            let response = try readWithAuthRefresh {
                try Self.read(AccountRequests.account(refreshToken: false), using: connection)
            }
            guard response.account != nil else { throw AppServerError.notLoggedIn }
            currentAccountResponse = response
            trace.account = didRefresh ? .refreshed : .ok
        } else {
            trace.account = .skipped
        }

        func readSnapshot() throws -> CodexQuotaSnapshot {
            guard let accountResponse = currentAccountResponse,
                  let account = accountResponse.account else { throw AppServerError.notLoggedIn }
            trace.failureStage = .snapshot
            if supplementalDataCache.useAccount(account) {
                AppLog.app.notice("额度缓存已丢弃: reason=accountChanged")
            }

            let rateLimitsRead = try readSupplemental(AccountRequests.rateLimits, expectedAccount: account, cache: &supplementalDataCache.rateLimits)
            trace.rateLimits = rateLimitsRead.step

            let usageRead = try readSupplemental(AccountRequests.usage, expectedAccount: account, cache: &supplementalDataCache.usage)
            trace.usage = usageRead.step

            trace.resetCredits = Self.resetCreditsStepResult(
                summary: rateLimitsRead.value?.rateLimitResetCredits,
                rateLimitsStep: rateLimitsRead.step
            )

            // 账户有效时保留登录状态, 允许额度和用量同时缺失

            let snapshot = try CodexQuotaSnapshot(
                accountResponse: accountResponse,
                rateLimitsResponse: rateLimitsRead.value,
                usageResponse: usageRead.value,
                isRateLimitsStale: rateLimitsRead.isStale,
                isUsageStale: usageRead.isStale
            )

            trace.failureStage = nil
            return snapshot
        }

        do {
            return try readSnapshot()
        } catch SupplementalReadError.accountChanged {
            // 等缓存字段的 inout 访问结束后再整轮重读, 已用过的认证刷新机会不能重置
            trace.account = .refreshed
            trace.rateLimits = nil
            trace.usage = nil
            trace.resetCredits = nil
            return try readSnapshot()
        }
    }

    private static func resetCreditsStepResult(
        summary: RateLimitResetCreditsSummary?,
        rateLimitsStep: CodexFetchTrace.StepResult
    ) -> CodexFetchTrace.StepResult {
        guard let summary else {
            return .missing
        }
        guard summary.availableCount > 0 else {
            return .skipped
        }
        guard summary.credits != nil else {
            return .missing
        }

        return rateLimitsStep == .cached ? .cached : .ok
    }

    private static func read<Value: Decodable>(
        _ request: AppServerRequest<Value>,
        using connection: AppServerConnection
    ) throws -> Value {
        do {
            return try connection.session.perform(request)
        } catch let error as AppServerError {
            if error.isAuthenticationRequired {
                throw AppServerError.authenticationRequired
            }
            if error.isUnsupportedMethod {
                throw AppServerError.unsupportedMethod
            }
            if error.isTransportFailure {
                throw AppServerError.serverConnectionClosed
            }
            throw error
        } catch {
            throw AppServerError.serverConnectionClosed
        }
    }

    private static func refreshAccount(using connection: AppServerConnection) throws -> AccountReadResponse {
        let response: AccountReadResponse
        do {
            response = try connection.session.perform(AccountRequests.account(refreshToken: true))
        } catch let error as AppServerError {
            if error.isTransportFailure {
                throw AppServerError.serverConnectionClosed
            }
            if error.isAuthenticationRequired {
                throw AppServerError.authenticationRequired
            }
            throw error
        } catch {
            throw AppServerError.serverConnectionClosed
        }

        guard response.account != nil else { throw AppServerError.notLoggedIn }
        return response
    }

    /// 握手和账户读取成功即可保留连接, 账户为空时继续监听登录变化
    private static func openConnection(
        socketURL: URL,
        logStorage: AppServerLogStore?
    ) throws -> (connection: AppServerConnection, initialAccountResponse: AccountReadResponse) {
        let session: AccountSession
        do {
            session = try AccountSession(socketURL: socketURL, logStorage: logStorage)
        } catch {
            logStorage?.recordFailure(message: error.localizedDescription)
            if case AppServerError.serverTimeout = error { throw error }
            throw AppServerError.serverConnectionClosed
        }

        do {
            let initialized = try session.initializeAccount()
            let connectionInfo = CodexServerConnectionInfo(
                socketPath: socketURL.path,
                version: initialized.version
            )

            return (AppServerConnection(session: session, connectionInfo: connectionInfo), initialized.account)
        } catch let error as AppServerError where error.isAuthenticationRequired {
            throw AppServerError.authenticationRequired
        } catch let AppServerError.unsupportedVersion(minimum) {
            throw AppServerError.unsupportedVersion(minimum: minimum)
        } catch {
            // app-server 交互细节写入日志窗口, 不重复写入系统日志
            logStorage?.recordFailure(
                message: String(
                    localized: "log.app-server.error.initialization-failed",
                    defaultValue: "\(error.localizedDescription)"
                )
            )
            if case AppServerError.serverTimeout = error { throw error }
            throw AppServerError.serverConnectionClosed
        }
    }
}

private nonisolated struct AppServerConnection {
    let session: AccountSession
    let connectionInfo: CodexServerConnectionInfo
}
