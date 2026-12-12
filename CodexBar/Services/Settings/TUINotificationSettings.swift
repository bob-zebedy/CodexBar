import Combine
import Foundation
import os

/// Codex TUI 通知设置, 通过 app-server 读写用户级 config.toml
@MainActor
final class TUINotificationSettings: ObservableObject {
    @Published private(set) var isEnabled: Bool?
    @Published private(set) var isUpdating = false
    @Published private(set) var errorMessage: String?

    var isAvailable: Bool {
        isEnabled != nil
    }

    private let read: @MainActor () async throws -> Bool
    private let write: @MainActor (Bool) async throws -> Void
    private let updateCoordinator = RefreshTaskCoordinator()
    private var isConnected = false
    private var connectionObserver: AnyCancellable?

    convenience init(codexStatusService: CodexStatusService, connectionAvailability: AnyPublisher<Bool, Never>) {
        self.init(
            connectionAvailability: connectionAvailability,
            read: { try await codexStatusService.areTUINotificationsEnabled() },
            write: { try await codexStatusService.setTUINotificationsEnabled($0) }
        )
    }

    init(
        connectionAvailability: AnyPublisher<Bool, Never>,
        read: @escaping @MainActor () async throws -> Bool,
        write: @escaping @MainActor (Bool) async throws -> Void
    ) {
        self.read = read
        self.write = write
        connectionObserver = connectionAvailability
            .removeDuplicates()
            .sink { [weak self] connected in
                self?.updateConnection(connected)
            }
    }

    private func updateConnection(_ connected: Bool) {
        isConnected = connected
        if connected {
            refresh()
        } else {
            // 断开后丢弃在途结果, 展示占位不能写回 Codex 配置
            updateCoordinator.cancel()
            isEnabled = nil
            isUpdating = false
            errorMessage = nil
        }
    }

    func refresh() {
        guard isConnected, !isUpdating else {
            return
        }

        runLatestUpdate(.read)
    }

    func setEnabled(_ enabled: Bool) {
        guard isAvailable, !isUpdating, enabled != isEnabled else {
            return
        }
        AppLog.settings.notice("Codex TUI 通知变更: enabled=\(enabled ? 1 : 0)")

        runLatestUpdate(.write(enabled))
    }

    /// 操作文案和日志阶段在这里定义, 使用固定字面量方便检索
    private enum ConfigOperation {
        case read
        case write(Bool)

        var errorPrefix: String {
            switch self {
            case .read: String(localized: "codex-tui-notifications.error.read-failed")
            case .write: String(localized: "codex-tui-notifications.error.write-failed")
            }
        }

        var logStage: String {
            switch self {
            case .read: "read"
            case .write: "write"
            }
        }
    }

    private func runLatestUpdate(_ operation: ConfigOperation) {
        isUpdating = true
        errorMessage = nil
        updateCoordinator.start { [weak self] generation in
            guard let self else { return }
            defer {
                updateCoordinator.finish(generation) {
                    isUpdating = false
                }
            }

            do {
                guard updateCoordinator.canCommit(generation) else { return }
                if case let .write(enabled) = operation {
                    try await write(enabled)
                    guard updateCoordinator.canCommit(generation) else { return }
                }
                let enabledOnServer = try await read()
                guard updateCoordinator.canCommit(generation) else { return }
                if case let .write(expected) = operation, enabledOnServer != expected {
                    throw SettingsError.verificationFailed
                }
                isEnabled = enabledOnServer
            } catch is CancellationError {
                return
            } catch {
                guard updateCoordinator.canCommit(generation) else {
                    return
                }
                let logStage = operation.logStage
                let details = LogFields.joined(
                    "stage=\(logStage)",
                    "detail=\(error.localizedDescription)"
                )
                AppLog.settings.error("Codex TUI 通知失败: \(details, privacy: .public)")
                errorMessage = operation.errorPrefix
                if case .read = operation {
                    isEnabled = nil
                }
            }
        }
    }

    private enum SettingsError: LocalizedError {
        case verificationFailed

        var errorDescription: String? {
            String(localized: "codex-tui-notifications.error.state-mismatch")
        }
    }
}
