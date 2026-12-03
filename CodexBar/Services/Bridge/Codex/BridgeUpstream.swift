import Foundation

/// 实时连接要留住等待 RPC 响应时收到的通知, 历史连接读完分页就关闭
nonisolated enum BridgeConnectionPurpose: Equatable, Sendable {
    case live(BridgeFormCapabilities), history
}

nonisolated struct BridgeFormCapabilities: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let standardInput = Self(rawValue: 1)
    static let legacyForm = Self(rawValue: 2)
    static let openAIForm = Self(rawValue: 4)

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    init(_ modes: Set<BridgeElicitationMode>, standardInput: Bool) {
        self = []
        if standardInput, modes.contains(.form) {
            insert(.standardInput)
        }
        if modes.contains(.legacyOpenAIForm) {
            insert(.legacyForm)
        }
        if modes.contains(.openAIForm) {
            insert(.openAIForm)
        }
    }

    var extensions: [String: Any] {
        var result: [String: Any] = [:]
        if contains(.legacyForm) {
            result["openai/form"] = [:]
        }
        if contains(.openAIForm) {
            result["openai/elicitation"] = ["form": [:]]
        }
        if contains(.standardInput) {
            result["openai/standard-form-input"] = [:]
        }
        return result
    }
}

nonisolated protocol BridgeUpstream: AnyObject {
    func call(_ method: String, _ params: [String: BridgeJSON]) throws -> BridgeJSON
    func pollEvent() throws -> BridgeJSON?
    func answer(_ method: BridgeRPCRequest.Method, id: BridgeJSON, result: BridgeJSON) throws
    func reject(_ method: String, id: BridgeJSON) throws
    func close(waitForPeer: Bool)
    func closeImmediately()
}

final nonisolated class BridgeControlConnection: BridgeUpstream {
    private static let connectionName = "bridge"
    private static let logPolicy = AppServerLogPolicy.bridge
    static let maximumMessageSize = 8 * 1024 * 1024
    private let session: AppServerSession

    init(socket: URL, purpose: BridgeConnectionPurpose, logs: AppServerLogStore = .shared) throws {
        let extensions: [String: Any] = if case let .live(capabilities) = purpose {
            capabilities.extensions
        } else {
            [:]
        }
        session = try AppServerSession(
            socketURL: socket, retainsNotifications: purpose != .history, maximumQueuedNotificationBytes: Self.maximumMessageSize,
            logStorage: logs, connectionName: Self.connectionName, logPolicy: Self.logPolicy, maximumMessageSize: Self.maximumMessageSize
        )
        try session.initialize(clientName: "codexbar_bridge", minimumVersion: CodexVersionReader.minimumAppServerVersion, extensions: extensions)
    }

    func call(_ method: String, _ params: [String: BridgeJSON]) throws -> BridgeJSON {
        let object = try params.mapValues { try $0.rpcParameter() }
        return try session.request(method, params: object)
    }

    func pollEvent() throws -> BridgeJSON? {
        guard let data = try session.nextEvent(waitIfEmpty: false) else { return nil }
        return try JSONDecoder().decode(BridgeJSON.self, from: data)
    }

    func answer(_ method: BridgeRPCRequest.Method, id: BridgeJSON, result: BridgeJSON) throws {
        try sendResponse(["id": id, "result": result], method: method.rawValue)
    }

    func reject(_ method: String, id: BridgeJSON) throws {
        let response: BridgeJSON = ["id": id, "error": ["code": .integer(-32601), "message": "Unsupported Bridge request"]]
        try sendResponse(response, method: method)
    }

    private func sendResponse(_ response: BridgeJSON, method: String) throws {
        let payload = try response.data()
        try session.sendMessage(
            payload, method: method,
            logText: Self.logPolicy.payload(payload, method: method, elicitation: BridgeLogPayload.elicitationResponse(response))
        )
    }

    func close(waitForPeer: Bool = true) {
        session.close(waitForPeer: waitForPeer)
    }

    func closeImmediately() {
        session.closeImmediately()
    }
}

private nonisolated extension BridgeJSON {
    func rpcParameter() throws -> Any {
        switch self {
        case let .object(fields): try fields.mapValues { try $0.rpcParameter() }
        case let .array(values): try values.map { try $0.rpcParameter() }
        case let .string(value): value
        case let .integer(value): value
        case .number:
            // 浮点数沿用原有的数字表示, 非有限值由编码器抛错
            try JSONSerialization.jsonObject(with: data(), options: .fragmentsAllowed)
        case let .bool(value): value
        case .null: NSNull()
        }
    }
}
