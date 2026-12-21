import Foundation

/// 界面和日志共用的错误分类, 同时用于判断能否重试和是否需要重连
nonisolated enum AppServerError: LocalizedError {
    case serverTimeout
    case serverConnectionClosed
    case invalidServerResponse
    case messageTooLarge(bytes: UInt64, limit: Int)
    case invalidResponsePayload
    case serverError(AppServerRPCError)
    case unsupportedMethod
    case unsupportedVersion(minimum: String)
    case notLoggedIn
    case authenticationRequired

    var errorDescription: String? {
        switch self {
        case .serverTimeout:
            String(localized: "codex-status.app-server.error.server-timeout")
        case .serverConnectionClosed:
            String(localized: "codex-status.app-server.error.connection-closed")
        case .invalidServerResponse, .invalidResponsePayload:
            String(localized: "codex-status.app-server.error.invalid-response")
        case let .messageTooLarge(bytes, limit):
            "Codex app-server message too large: \(bytes) bytes, limit \(limit) bytes"
        case let .serverError(error):
            error.message
        case .unsupportedMethod:
            String(localized: "codex-status.app-server.error.unsupported-method")
        case let .unsupportedVersion(minimum):
            String(localized: "codex-version.requirement", defaultValue: "\(minimum)")
        case .authenticationRequired:
            "Codex account authentication required"
        case .notLoggedIn:
            String(localized: "codex-status.account.error.not-logged-in")
        }
    }

    /// 未登录或服务端要求认证时返回 true, 调用方可单独处理 notLoggedIn
    var isAuthenticationRequired: Bool {
        switch self {
        case .notLoggedIn, .authenticationRequired:
            true
        default:
            serverErrorMessageContains("codex account authentication required")
        }
    }

    /// codex app-server 不支持的方法
    var isUnsupportedMethod: Bool {
        switch self {
        case .unsupportedMethod:
            true
        default:
            serverErrorCode == -32601 || serverErrorMessageContains("Invalid request: unknown variant")
        }
    }

    var isRetriableServerError: Bool {
        guard case .serverError = self else {
            return false
        }

        return !isAuthenticationRequired && !isUnsupportedMethod && !isProtocolOrParameterFailure
    }

    /// 多种错误共用 -32600, 只有确认缺少对应会话的历史或模型提供方配置有问题时才隔离该会话
    func isThreadUnavailable(for threadID: String) -> Bool {
        guard case let .serverError(error) = self, error.code == -32600 else { return false }
        if error.message == "no rollout found for thread id \(threadID)" {
            return true
        }
        guard let data = error.data, let detail = try? JSONDecoder().decode(ThreadErrorData.self, from: data) else { return false }
        switch detail.type {
        case "modelProviderMismatch", "modelProviderNotConfigured", "modelProviderPolicyConflict":
            return true
        default:
            return false
        }
    }

    private struct ThreadErrorData: Decodable { let type: String }

    /// 请求参数或协议格式有误时, 原样重发仍会失败
    var isProtocolOrParameterFailure: Bool {
        switch self {
        case .invalidResponsePayload, .unsupportedMethod, .unsupportedVersion:
            true
        case .serverError:
            [-32700, -32600, -32602].contains(serverErrorCode ?? 0) || serverErrorMessageContains("invalid params")
                || serverErrorMessageContains("invalid request")
                || serverErrorMessageContains("missing field")
                || serverErrorMessageContains("unknown field")
                || serverErrorMessageContains("invalid type")
        default:
            false
        }
    }

    /// 断线, 超时, 消息过大或 JSON-RPC 响应结构无效时需要重建会话
    var isTransportFailure: Bool {
        switch self {
        case .serverConnectionClosed, .serverTimeout, .invalidServerResponse, .messageTooLarge:
            true
        default:
            false
        }
    }

    private var serverErrorCode: Int? {
        guard case let .serverError(error) = self else { return nil }
        return error.code
    }

    private func serverErrorMessageContains(_ keyword: String) -> Bool {
        guard case let .serverError(error) = self else {
            return false
        }

        return error.message.range(of: keyword, options: .caseInsensitive) != nil
    }
}
