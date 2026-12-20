import Foundation
import os

/// 启动和连接恢复只补启缺失的服务, 重启必须由设置页单独确认
actor AppServerStartup {
    private let environment: [String: String]
    private let installations: CodexInstallations?
    private let probeConnection: @Sendable () throws -> Void
    private let commandTimeout: TimeInterval
    private let restartTimeout: TimeInterval
    private let readinessAttempts: Int
    private let onDaemonRestart: @MainActor @Sendable (RestartPhase) -> Void
    private var onFirstReady: (@MainActor @Sendable () -> Void)?
    enum Trigger { case automatic, manual, confirmedRestart }
    enum RestartPhase: Sendable { case started, succeeded, failed }
    private enum Command: String { case start, restart }

    private let now: @Sendable () -> ContinuousClock.Instant
    private var lastFailure: (any Error)?
    private var automaticAttempts = 0
    private var retryAfter: ContinuousClock.Instant?
    private var inFlight: (id: UUID, task: Task<Void, any Error>)?
    private var waiters = Set<UUID>()
    private var unfinishedProcess: Process?

    init(
        socketURL: URL = CodexPaths.appServerSocket(),
        environment: [String: String] = CodexPaths.environment,
        installations: CodexInstallations? = nil,
        commandTimeout: TimeInterval = 15,
        restartTimeout: TimeInterval = 720,
        readinessAttempts: Int = 10,
        probeConnection: (@Sendable () throws -> Void)? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        onDaemonRestart: @escaping @MainActor @Sendable (RestartPhase) -> Void = { _ in },
        onFirstReady: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.now = now
        self.onDaemonRestart = onDaemonRestart
        self.onFirstReady = onFirstReady
        self.environment = environment
        self.installations = installations
        self.commandTimeout = commandTimeout
        self.restartTimeout = restartTimeout
        self.readinessAttempts = max(1, readinessAttempts)
        self.probeConnection = probeConnection ?? {
            let connection = try AppServerSession(socketURL: socketURL, logStorage: nil, connectionName: "startup")
            connection.close(waitForPeer: false)
        }
    }

    // MARK: - 共享启动请求与取消

    func ensureStarted(trigger: Trigger = .automatic) async throws {
        do {
            try await waitForAttempt(trigger: trigger)
        } catch let error as StartupError where trigger == .manual {
            switch error {
            case .retryDeferred, .retryExhausted:
                // 手动请求可能等到了自动重试受限的结果, 等这次尝试结束后再单独试一次
                try await waitForAttempt(trigger: .manual)
            default: throw error
            }
        }
        if let onFirstReady {
            self.onFirstReady = nil
            await onFirstReady()
        }
    }

    private func waitForAttempt(trigger: Trigger) async throws {
        try Task.checkCancellation()
        let operation: (id: UUID, task: Task<Void, any Error>)
        if let inFlight {
            // 启动成功不能当作重启成功, 也不排队重复执行重启
            guard trigger != .confirmedRestart else { throw StartupError.busy }
            operation = inFlight
        } else {
            operation = (UUID(), Task {
                if trigger == .confirmedRestart {
                    try await self.restart()
                } else {
                    try await self.startIfAbsent(trigger: trigger)
                }
            })
            inFlight = operation
        }
        let waiter = UUID()
        waiters.insert(waiter)
        defer {
            if inFlight?.id == operation.id {
                inFlight = nil
                waiters.removeAll()
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await operation.task.value
                try Task.checkCancellation()
            } onCancel: {
                Task { await self.cancelWaiter(waiter, operationID: operation.id) }
            }
        } catch {
            if inFlight?.id == operation.id {
                switch error {
                case is CancellationError, StartupError.retryDeferred, StartupError.retryExhausted: break
                default: lastFailure = error
                }
            }
            throw error
        }
    }

    private func cancelWaiter(_ waiter: UUID, operationID: UUID) {
        guard inFlight?.id == operationID else { return }
        waiters.remove(waiter)
        // 一个调用方取消不影响其他等待者, 最后一个离开后才取消命令
        if waiters.isEmpty {
            inFlight?.task.cancel()
        }
    }

    // MARK: - 连接探测与按需启动

    private func verifyConnectionReadiness() throws {
        try probeConnection()
        automaticAttempts = 0
        retryAfter = nil
        lastFailure = nil
    }

    private func startIfAbsent(trigger: Trigger) async throws {
        try Task.checkCancellation()
        do {
            try verifyConnectionReadiness()
            return
        } catch let error as AppServerConnectionError where error.serverIsAbsent {
            // 只有明确缺少监听者才启动, 权限或协议错误不改变服务状态
        }

        guard unfinishedProcess?.isRunning != true else { throw StartupError.notReady }
        unfinishedProcess = nil
        if trigger == .automatic {
            guard automaticAttempts < 3 else { throw StartupError.retryExhausted(lastFailure) }
            guard retryAfter.map({ now() >= $0 }) ?? true else { throw StartupError.retryDeferred(lastFailure) }
            automaticAttempts += 1
        }
        retryAfter = now().advanced(by: .seconds(60))
        let executable = try await supportedExecutable(for: .start)
        try Task.checkCancellation()
        // 能力检测期间其他客户端可能已经启动服务
        do {
            try verifyConnectionReadiness()
            return
        } catch let error as AppServerConnectionError where error.serverIsAbsent {}

        AppLog.codex.notice("Codex 后台服务启动请求已发送")
        let result = await BoundedProcess.runAsync(
            executable: executable,
            arguments: ["app-server", "daemon", "start"],
            timeout: commandTimeout,
            environment: environment
        )
        unfinishedProcess = result.runningProcess
        try Task.checkCancellation()
        // 命令失败也探测一次, 允许与其他客户端并发启动后复用已就绪的服务
        for attempt in 0 ..< readinessAttempts {
            do {
                try verifyConnectionReadiness()
                AppLog.codex.notice("Codex 后台服务已就绪: source=daemonStart")
                return
            } catch let error as AppServerConnectionError where error.serverIsAbsent {
                if result.timedOut {
                    throw StartupError.timeout
                }
                guard result.exitCode == 0 else { throw StartupError.commandFailed(result.exitCode) }
                guard attempt + 1 < readinessAttempts else { throw StartupError.notReady }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func restart() async throws {
        guard unfinishedProcess?.isRunning != true else { throw StartupError.busy }
        let executable = try await supportedExecutable(for: .restart)
        try Task.checkCancellation()
        await onDaemonRestart(.started)
        do {
            try await runRestart(executable: executable)
            await onDaemonRestart(.succeeded)
        } catch {
            await onDaemonRestart(.failed)
            throw error
        }
    }

    private func runRestart(executable: URL) async throws {
        try Task.checkCancellation()
        // CLI 可能先等待管理锁, 再等待旧服务退出, 不能套用启动命令的短超时
        let result = await BoundedProcess.runAsync(
            executable: executable, arguments: ["app-server", "daemon", "restart"],
            timeout: restartTimeout, environment: environment
        )
        unfinishedProcess = result.runningProcess
        try Task.checkCancellation()
        guard !result.timedOut else { throw StartupError.restartTimeout }
        guard result.exitCode == 0 else { throw StartupError.restartFailed(result.exitCode) }
        try verifyConnectionReadiness()
    }

    private func supportedExecutable(for command: Command) async throws -> URL {
        let installations = installations ?? CodexPaths.resolveInstallations(environment: environment)
        let paths = [installations.standalonePath, installations.bundledPath].compactMap(\.self)
        guard !paths.isEmpty else { throw StartupError.notInstalled }
        var checked = Set<String>()
        var hasSupportedVersion = false
        for path in paths where checked.insert(CodexPaths.canonicalPath(path)).inserted {
            try Task.checkCancellation()
            let executable = URL(fileURLWithPath: path)
            let version = await BoundedProcess.runAsync(
                executable: executable, arguments: ["--version"], timeout: 2.5, environment: environment
            )
            unfinishedProcess = version.runningProcess
            try Task.checkCancellation()
            guard version.runningProcess == nil else { throw StartupError.notReady }
            guard version.exitCode == 0,
                  CodexVersionReader.isVersion(version.output, atLeast: CodexVersionReader.minimumAppServerVersion) == true else { continue }
            hasSupportedVersion = true
            let result = await BoundedProcess.runAsync(
                executable: executable,
                arguments: ["app-server", "daemon", command.rawValue, "--help"],
                timeout: 2.5,
                environment: environment
            )
            unfinishedProcess = result.runningProcess
            try Task.checkCancellation()
            guard result.runningProcess == nil else { throw StartupError.notReady }
            if result.exitCode == 0, result.output.contains("daemon \(command.rawValue)") {
                return executable
            }
        }
        guard hasSupportedVersion else { throw AppServerError.unsupportedVersion(minimum: CodexVersionReader.minimumAppServerVersion) }
        throw command == .start ? StartupError.unsupportedCommand : StartupError.unsupportedRestart
    }

    nonisolated enum StartupError: LocalizedError {
        case notInstalled
        case unsupportedCommand
        case unsupportedRestart
        case busy
        case restartTimeout
        case restartFailed(Int32)
        case timeout
        case commandFailed(Int32)
        case notReady
        case retryDeferred((any Error)?)
        case retryExhausted((any Error)?)

        var isMissingInstallation: Bool {
            switch self {
            case .notInstalled: true
            case let .retryDeferred(reason), let .retryExhausted(reason):
                (reason as? StartupError)?.isMissingInstallation == true
            default: false
            }
        }

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                String(localized: "codex.daemon.not-installed")
            case .unsupportedCommand:
                String(localized: "codex.daemon.unsupported-command")
            case .unsupportedRestart:
                String(localized: "codex.daemon.unsupported-restart")
            case .busy:
                String(localized: "codex.daemon.busy")
            case .restartTimeout:
                String(localized: "codex.daemon.restart-timeout")
            case let .restartFailed(code):
                String(localized: "codex.daemon.restart-failed", defaultValue: "\(code)")
            case .timeout:
                String(localized: "codex.daemon.timeout")
            case let .commandFailed(code):
                String(localized: "codex.daemon.command-failed", defaultValue: "\(code)")
            case .notReady:
                String(localized: "codex.daemon.not-ready")
            case let .retryDeferred(reason), let .retryExhausted(reason):
                reason?.localizedDescription ?? ""
            }
        }
    }
}
