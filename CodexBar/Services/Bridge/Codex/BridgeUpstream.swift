import Foundation

/// 实时连接要留住等待 RPC 响应时收到的通知, 历史连接读完分页就关闭
nonisolated enum BridgeConnectionPurpose: Sendable {
    case live, history
}

nonisolated protocol BridgeUpstream: AnyObject {
    func call(_ method: String, _ params: BridgeJSON) throws -> BridgeJSON
    func next() throws -> BridgeJSON?
    func answer(_ method: BridgeRPCRequest.Method, id: BridgeJSON, result: BridgeJSON) throws
    func reject(_ method: String, id: BridgeJSON) throws
    func close()
}

final nonisolated class BridgeControlConnection: BridgeUpstream {
    static let connectionName = "bridge"
    static let maximumMessageSize = 8 * 1024 * 1024
    private let session: AppServerSession

    init(socket: URL, purpose: BridgeConnectionPurpose, logs: AppServerLogStore = .shared) throws {
        session = try AppServerSession(socketURL: socket, retainsNotifications: purpose == .live, logStorage: logs, connectionName: Self.connectionName, maximumMessageSize: Self.maximumMessageSize)
        try session.initialize(clientName: "codexbar_bridge", minimumVersion: CodexVersionReader.minimumAppServerVersion)
    }

    func call(_ method: String, _ params: BridgeJSON) throws -> BridgeJSON {
        let object = try params.fields?.mapValues { try $0.rpcParameter() }
            ?? (JSONSerialization.jsonObject(with: params.data()) as? [String: Any] ?? [:])
        return try session.request(method, params: object)
    }

    func next() throws -> BridgeJSON? {
        guard let data = try session.nextEvent() else { return nil }
        return try JSONDecoder().decode(BridgeJSON.self, from: data)
    }

    func answer(_ method: BridgeRPCRequest.Method, id: BridgeJSON, result: BridgeJSON) throws {
        try session.sendMessage(BridgeJSON.object(["id": id, "result": result]).data(), method: method.rawValue)
    }

    func reject(_ method: String, id: BridgeJSON) throws {
        let response: BridgeJSON = ["id": id, "error": ["code": .integer(-32601), "message": "Unsupported Bridge request"]]
        try session.sendMessage(response.data(), method: method)
    }

    func close() {
        session.close()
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
