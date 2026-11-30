import CryptoKit
import Darwin
import Foundation
import os

nonisolated struct AppServerConnectionError: LocalizedError {
    let code: Int32

    var serverIsAbsent: Bool {
        code == ENOENT || code == ECONNREFUSED
    }

    var errorDescription: String? {
        String(localized: "codex-status.app-server.error.connection-closed") + " (\(String(cString: strerror(code))), errno=\(code))"
    }
}

/// 每条连接由所属 actor 独占, 通过 Unix WebSocket 访问 Codex 后台服务, 不拥有 daemon 生命周期
final nonisolated class AppServerSession {
    private var descriptor: Int32 = -1
    private var nextID = 0
    private var notifications: [Data] = []
    private var accountChange: AccountChange?
    private let logStorage: AppServerLogStore?
    private let socketPath: String
    private let connectionName: String
    private var isBridgeConnection: Bool {
        connectionName == BridgeControlConnection.connectionName
    }

    private let retainsNotifications: Bool
    private var exchangeDeadline: ContinuousClock.Instant?
    var isOpen: Bool {
        descriptor >= 0
    }

    static let defaultMaximumMessageSize = 64 * 1024 * 1024
    private let maximumMessageSize: Int

    init(
        socketURL: URL,
        handshakePath: StaticString = "/",
        retainsNotifications: Bool = true,
        logStorage: AppServerLogStore?,
        connectionName: String = "activity",
        recordsConnectionAttempts: Bool = true,
        maximumMessageSize: Int = AppServerSession.defaultMaximumMessageSize
    ) throws {
        socketPath = socketURL.path
        self.logStorage = logStorage
        self.connectionName = connectionName
        self.retainsNotifications = retainsNotifications
        self.maximumMessageSize = maximumMessageSize
        let connectionLogID = recordsConnectionAttempts
            ? logStorage?.recordConnection(method: "connection/open", detail: socketPath, connection: connectionName, status: .pending)
            : nil
        do {
            descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { throw AppServerConnectionError(code: errno) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            guard let path = try CodexPaths.unixSocketPath(socketURL) else { throw AppServerConnectionError(code: ENAMETOOLONG) }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if result != 0 {
                let code = errno
                guard code == EINPROGRESS else { throw AppServerConnectionError(code: code) }
                guard try ready(Int16(POLLOUT), before: ContinuousClock.now.advanced(by: .seconds(2))) else {
                    throw AppServerError.serverTimeout
                }
                var socketError: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &size) == 0 else {
                    throw AppServerConnectionError(code: errno)
                }
                guard socketError == 0 else { throw AppServerConnectionError(code: socketError) }
            }
            var enabled: Int32 = 1
            _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
            try handshake(path: handshakePath)
            if let connectionLogID {
                logStorage?.finishRequest(connectionLogID, response: socketPath, connection: connectionName)
            } else if !recordsConnectionAttempts {
                logStorage?.recordConnection(method: "connection/open", detail: socketPath, connection: connectionName, status: .success)
            }
        } catch {
            if let connectionLogID {
                logStorage?.failRequest(connectionLogID, message: error.localizedDescription, connection: connectionName)
            }
            close(recordsEvent: recordsConnectionAttempts)
            throw error
        }
    }

    deinit { close() }

    func close(recordsEvent: Bool = true) {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
        accountChange = nil
        notifications.removeAll()
        if recordsEvent {
            logStorage?.recordConnection(method: "connection/closed", detail: socketPath, connection: connectionName, status: .information)
        }
    }

    /// 最低版本以握手返回的 userAgent 为准, 本机安装的 CLI 可能是另一个版本
    /// 服务端未提供可解析的版本号时, 握手失败
    @discardableResult
    func initialize(clientName: String, minimumVersion: String, timeout: TimeInterval = 10, title: String? = nil) throws -> String {
        var clientInfo = ["name": clientName, "version": Bundle.main.shortVersionString.flatMap { $0.isEmpty ? nil : $0 } ?? "1.0.0"]
        clientInfo["title"] = title
        let result: Initialization = try request("initialize", params: [
            "clientInfo": clientInfo,
            "capabilities": ["experimentalApi": false]
        ], timeout: timeout)
        guard let firstToken = result.userAgent?.split(separator: " ").first,
              let slash = firstToken.firstIndex(of: "/") else {
            throw AppServerError.invalidServerResponse
        }
        let version = String(firstToken[firstToken.index(after: slash)...])
        guard let supported = CodexVersionReader.isVersion(version, atLeast: minimumVersion) else {
            throw AppServerError.invalidServerResponse
        }
        guard supported else {
            let error = AppServerError.unsupportedVersion(minimum: minimumVersion)
            if let logStorage {
                let details = LogFields.joined("current=\(version)", "minimum=\(minimumVersion)")
                AppLog.codex.notice("Codex 版本不支持: \(details, privacy: .public)")
                logStorage.recordFailure(message: error.localizedDescription, connection: connectionName)
            }
            throw error
        }
        try notify("initialized")
        return version
    }

    // MARK: - RPC 请求与推送

    func request<Response: Decodable>(_ method: String, params: [String: Any]? = nil, timeout: TimeInterval = 10) throws -> Response {
        try AppServerRequestBudget.checkCurrent()
        nextID += 1
        let payload = try AppServerRPC.encode(method: method, id: nextID, params: params)
        do {
            let response = try exchange(payload, id: nextID, method: method, threadID: params?["threadId"] as? String, timeout: timeout)
            return try AppServerRPC.decode(response, as: Response.self)
        } catch {
            if error is CancellationError || (error as? AppServerError)?.isTransportFailure == true {
                close()
            }
            throw error
        }
    }

    struct PendingRequest {
        let id: Int
        let logID: UUID?
        let threadID: String?
        let method: String
        let deadline: ContinuousClock.Instant
    }

    enum RequestPoll {
        case waiting
        case event(Data)
        case response([String: Any])
    }

    private struct IncomingMessage {
        let data: Data
        lazy var parsedObject = Result { try JSONSerialization.jsonObject(with: data) as? [String: Any] }
    }

    /// 活动连接分步等响应, 由所属 actor 在等待期间消费推送和处理取消
    func beginRequest(_ method: String, params: [String: Any]) throws -> PendingRequest {
        nextID += 1
        let payload = try AppServerRPC.encode(method: method, id: nextID, params: params)
        let request = PendingRequest(
            id: nextID,
            logID: logStorage?.beginRequest(method: method, payload: logPayload(payload, method: method), connection: connectionName),
            threadID: params["threadId"] as? String,
            method: method,
            deadline: ContinuousClock.now.advanced(by: .seconds(10))
        )
        do { try sendFrame(payload, opcode: 1) } catch {
            fail(request, error: error)
            throw error
        }
        return request
    }

    func poll(_ request: PendingRequest) throws -> RequestPoll {
        try Task.checkCancellation()
        guard ContinuousClock.now < request.deadline else { throw AppServerError.serverTimeout }
        guard var message = try receive(before: ContinuousClock.now.advanced(by: .seconds(0.02)), matchingResponseID: request.id) else { return .waiting }
        guard let object = try message.parsedObject.get() else {
            throw AppServerError.invalidServerResponse
        }
        if Self.isResponse(object, to: request.id) {
            finishResponseLog(request.logID, data: message.data, object: object, method: request.method, threadID: request.threadID)
            return .response(object)
        }
        return .event(message.data)
    }

    func fail(_ request: PendingRequest, error: Error) {
        if let logID = request.logID {
            logStorage?.failRequest(logID, message: error.localizedDescription, connection: connectionName)
        }
    }

    /// 等待响应时可能先收到推送, 需要保留通知的连接会按到达顺序将它们入队
    private func exchange(_ payload: Data, id: Int, method: String, threadID: String?, timeout: TimeInterval) throws -> [String: Any] {
        try AppServerRequestBudget.checkCurrent()
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        exchangeDeadline = deadline
        defer { exchangeDeadline = nil }
        let token = logStorage?.beginRequest(method: method, payload: logPayload(payload, method: method), connection: connectionName)
        do {
            try sendFrame(payload, opcode: 1)
            while ContinuousClock.now < deadline {
                try AppServerRequestBudget.checkCurrent()
                guard var message = try receive(before: deadline, matchingResponseID: id),
                      let object = try message.parsedObject.get() else { continue }
                if Self.isResponse(object, to: id) {
                    finishResponseLog(token, data: message.data, object: object, method: method, threadID: threadID)
                    return object
                }
                if retainsNotifications {
                    guard notifications.count < 4096 else { throw AppServerError.serverConnectionClosed }
                    notifications.append(message.data)
                }
            }
            throw AppServerError.serverTimeout
        } catch {
            if let token {
                logStorage?.failRequest(token, message: error.localizedDescription, connection: connectionName)
            }
            throw error
        }
    }

    func notify(_ method: String, params: [String: Any]? = nil) throws {
        try sendMessage(AppServerRPC.encode(method: method, id: nil, params: params), method: method)
    }

    func sendMessage(_ payload: Data, method: String) throws {
        do {
            try sendFrame(payload, opcode: 1)
            logStorage?.recordSent(method: method, payload: logPayload(payload, method: method), connection: connectionName)
        } catch {
            logStorage?.recordSent(method: method, payload: logPayload(payload, method: method), connection: connectionName, error: error.localizedDescription)
            throw error
        }
    }

    func takeAccountChange() -> AccountChange? {
        defer { accountChange = nil }
        return accountChange
    }

    func nextEvent() throws -> Data? {
        if !notifications.isEmpty {
            return notifications.removeFirst()
        }
        do {
            return try receive(before: ContinuousClock.now.advanced(by: .seconds(0.05)))?.data
        } catch {
            logStorage?.recordFailure(method: "connection/receive", message: error.localizedDescription, connection: connectionName, source: .connection)
            throw error
        }
    }

    // MARK: - WebSocket 握手与帧

    private func handshake(path: StaticString) throws {
        let key = Data((0 ..< 16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
        let text = "GET \(path) HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let token = logStorage?.beginRequest(method: "websocket/handshake", payload: text, connection: connectionName, source: .connection)
        var header = Data()
        do {
            try write(Data(text.utf8), before: deadline)
            while !header.suffix(4).elementsEqual([13, 10, 13, 10]), header.count < 16384 {
                try header.append(read(1, before: deadline))
            }
            guard let response = String(data: header, encoding: .utf8) else { throw AppServerError.invalidServerResponse }
            let expected = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            guard response.hasPrefix("HTTP/1.1 101 "), response.contains(expected) else {
                throw AppServerError.invalidServerResponse
            }
            if let token {
                logStorage?.finishRequest(token, response: response, connection: connectionName)
            }
        } catch {
            if let token {
                let received = String(data: header, encoding: .utf8) ?? header.base64EncodedString()
                logStorage?.failRequest(token, message: received.isEmpty ? error.localizedDescription : received + "\n" + error.localizedDescription, connection: connectionName)
            }
            throw error
        }
    }

    private func sendFrame(_ payload: Data, opcode: UInt8) throws {
        let mask = (0 ..< 4).map { _ in UInt8.random(in: .min ... .max) }
        var frame = Data([0x80 | opcode])
        if payload.count < 126 {
            frame.append(0x80 | UInt8(payload.count))
        } else if payload.count <= Int(UInt16.max) {
            frame.append(0xFE)
            frame.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 255)])
        } else {
            frame.append(0xFF)
            frame.append(contentsOf: (0 ..< 8).reversed().map { UInt8((UInt64(payload.count) >> ($0 * 8)) & 255) })
        }
        frame.append(contentsOf: mask)
        frame.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        do {
            try write(frame, before: ContinuousClock.now.advanced(by: .seconds(5)))
            if opcode != 1 {
                logStorage?.recordSent(method: controlMethod(opcode), payload: framePayload(payload), connection: connectionName)
            }
        } catch {
            if opcode != 1 {
                logStorage?.recordSent(
                    method: controlMethod(opcode),
                    payload: framePayload(payload),
                    connection: connectionName,
                    error: error.localizedDescription
                )
            }
            throw error
        }
    }

    private func receive(before deadline: ContinuousClock.Instant, matchingResponseID: Int? = nil) throws -> IncomingMessage? {
        guard try ready(Int16(POLLIN), before: deadline) else { return nil }
        let frameDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        var message = Data()
        var fragmented = false
        while true {
            let header = try [UInt8](read(2, before: frameDeadline))
            let opcode = header[0] & 15
            var length = UInt64(header[1] & 127)
            if length == 126 || length == 127 {
                length = try read(length == 126 ? 2 : 8, before: frameDeadline).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            }
            guard header[1] & 128 == 0, header[0] & 0x70 == 0, length <= UInt64(Int64.max),
                  opcode >= 8 ? ([8, 9, 10].contains(opcode) && header[0] & 128 != 0 && length <= 125)
                  : opcode == (fragmented ? 0 : 1) else { throw AppServerError.invalidServerResponse }
            let messageBytes = UInt64(message.count) + length
            guard opcode >= 8 || messageBytes <= maximumMessageSize else {
                // 正文尚未读取, 必须关闭连接, 不能把残留正文当作下一条消息
                close()
                throw AppServerError.messageTooLarge(bytes: messageBytes, limit: maximumMessageSize)
            }
            let payload = try read(Int(length), before: frameDeadline)
            if opcode >= 8 {
                logStorage?.recordReceived(method: controlMethod(opcode), payload: framePayload(payload), connection: connectionName)
            }
            if opcode == 8 {
                throw AppServerError.serverConnectionClosed
            }
            if opcode == 9 {
                try sendFrame(payload, opcode: 10)
                if !fragmented, try !ready(Int16(POLLIN), before: deadline) {
                    return nil
                }
                continue
            }
            if opcode == 10 {
                if !fragmented, try !ready(Int16(POLLIN), before: deadline) {
                    return nil
                }
                continue
            }
            message.append(payload)
            if header[0] & 128 != 0 {
                var incoming = IncomingMessage(data: message)
                if !retainsNotifications,
                   let object = try? incoming.parsedObject.get(),
                   let method = object["method"] as? String, let change = AccountChange(method: method) {
                    accountChange = change.merging(accountChange)
                }
                recordIncoming(&incoming, matchingResponseID: matchingResponseID)
                // 畸形响应也不能进入通知队列, 活动读取器只消费带方法名的事件
                if let object = try? incoming.parsedObject.get(), object["method"] == nil,
                   object["result"] != nil || object["error"] != nil, AppServerRPC.isBoolean(object["id"]) {
                    return nil
                }
                return incoming
            }
            fragmented = true
        }
    }

    // MARK: - 消息识别与日志

    private static func isResponse(_ object: [String: Any]?, to id: Int) -> Bool {
        AppServerRPC.integer(object?["id"]) == id && (object?["result"] != nil || object?["error"] != nil)
    }

    /// 在完整消息首次读取时记录, 队列取出和业务消费不重复写日志
    private func recordIncoming(_ message: inout IncomingMessage, matchingResponseID: Int?) {
        guard let logStorage else { return }
        let object = try? message.parsedObject.get()
        if let matchingResponseID, Self.isResponse(object, to: matchingResponseID) {
            return
        }
        if !isBridgeConnection, BridgeLogPrivacy.shared.trackThreadsAndCheckRedaction(object) {
            return
        }
        guard shouldRecordIncoming(object) else { return }
        let method = object?["method"] as? String ?? "app-server/message"
        logStorage.recordReceived(method: method, payload: logPayload(message.data, method: method), connection: connectionName)
    }

    /// Bridge 日志略过回答的文本分片, 其他连接按方法筛选活动和诊断消息
    /// 这里仅决定是否写日志, 消息是否入队由连接用途决定
    private func shouldRecordIncoming(_ object: [String: Any]?) -> Bool {
        guard let object, let method = object["method"] as? String else { return true }
        let kind = AppServerActivityProtocol.kind(for: method)
        if isBridgeConnection {
            return object["id"] != nil || kind != .replyProgress
        }
        if method == "error" || method == "warning" || method == "thread/tokenUsage/updated" || AccountChange(method: method) != nil {
            return true
        }
        switch kind.category {
        case .progress, .ignored: return false
        case .state, .presentation: break
        }
        switch method {
        case "item/started", "item/completed":
            guard let params = object["params"] as? [String: Any],
                  let item = params["item"] as? [String: Any], let type = item["type"] as? String else { return true }
            return AppServerActivityProtocol.observes(itemType: type)
        case "mcpServer/elicitation/request":
            return (object["params"] as? [String: Any])?["mode"] as? String != "openai/userVerification"
        default:
            return true
        }
    }

    private func controlMethod(_ opcode: UInt8) -> String {
        switch opcode {
        case 8: "websocket/close"
        case 9: "websocket/ping"
        case 10: "websocket/pong"
        default: "websocket/opcode/\(opcode)"
        }
    }

    private func logPayload(_ data: Data, method: String) -> String {
        isBridgeConnection ? BridgeLogPayload.text(data, method: method) : framePayload(data)
    }

    private func finishResponseLog(_ id: UUID?, data: Data, object: [String: Any], method: String, threadID: String?) {
        guard let logStorage, let id else { return }
        let text = !isBridgeConnection && BridgeLogPrivacy.shared.trackThreadsAndCheckRedaction(object, threadID: threadID, method: method) ? "{}" : logPayload(data, method: method)
        if object["error"] != nil {
            logStorage.failRequest(id, message: text, connection: connectionName)
        } else {
            logStorage.finishRequest(id, response: text, connection: connectionName)
        }
    }

    private func framePayload(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? "base64:" + data.base64EncodedString()
    }

    // MARK: - 套接字读写

    private func ready(_ events: Int16, before deadline: ContinuousClock.Instant) throws -> Bool {
        try AppServerRequestBudget.checkCurrent()
        guard descriptor >= 0 else { throw AppServerError.serverConnectionClosed }
        let deadline = min(deadline, exchangeDeadline ?? deadline, AppServerRequestBudget.current?.deadline ?? deadline)
        var descriptor = pollfd(fd: descriptor, events: events, revents: 0)
        while ContinuousClock.now < deadline {
            try AppServerRequestBudget.checkCurrent()
            let result = Darwin.poll(&descriptor, 1, Int32(max(1, min(100, TimeInterval(ContinuousClock.now.duration(to: deadline)) * 1000))))
            if result < 0, errno == EINTR {
                continue
            }
            guard result >= 0 else { throw AppServerError.serverConnectionClosed }
            if result == 0 {
                continue
            }
            if descriptor.revents & events != 0 {
                return true
            }
            throw AppServerError.serverConnectionClosed
        }
        return false
    }

    private func read(_ count: Int, before deadline: ContinuousClock.Instant) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: min(count, 65536))
        while result.count < count {
            guard try ready(Int16(POLLIN), before: deadline) else { throw AppServerError.serverTimeout }
            let size = recv(descriptor, &buffer, min(buffer.count, count - result.count), 0)
            if size < 0, errno == EINTR || errno == EAGAIN {
                continue
            }
            guard size > 0 else { throw AppServerError.serverConnectionClosed }
            result.append(contentsOf: buffer.prefix(size))
        }
        return result
    }

    private func write(_ data: Data, before deadline: ContinuousClock.Instant) throws {
        var offset = 0
        while offset < data.count {
            guard try ready(Int16(POLLOUT), before: deadline) else { throw AppServerError.serverTimeout }
            let size = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress!.advanced(by: offset), data.count - offset, 0) }
            if size < 0, errno == EINTR || errno == EAGAIN {
                continue
            }
            guard size > 0 else { throw AppServerError.serverConnectionClosed }
            offset += size
        }
    }

    private struct Initialization: Decodable { let userAgent: String? }
}
