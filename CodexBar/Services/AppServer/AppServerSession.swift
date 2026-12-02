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

/// 所属 actor 独占这条 Unix WebSocket 连接, 关闭连接不会停止 Codex 后台服务
final nonisolated class AppServerSession {
    private var descriptor: Int32 = -1
    private var nextID = 0
    private var notifications: [Data] = []
    private var notificationBytes = 0
    private var accountChange: AccountChange?
    private let logStorage: AppServerLogStore?
    private let socketPath: String
    private let connectionName: String
    private var isBridgeConnection: Bool {
        connectionName == BridgeControlConnection.connectionName
    }

    private let retainsNotifications: Bool
    private var frameReader = AppServerWebSocket.Reader()
    private var readBuffer = [UInt8](repeating: 0, count: 65536)
    private struct PendingPong {
        var bytes: Data
        let payload: Data
        let deadline = ContinuousClock.now + .seconds(5)
    }

    private var pendingPong: PendingPong?
    private var exchangeDeadline: ContinuousClock.Instant?
    private var closeDeadline: ContinuousClock.Instant?
    var isOpen: Bool {
        descriptor >= 0 && closeDeadline == nil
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
            closeImmediately(recordsEvent: recordsConnectionAttempts)
            throw error
        }
    }

    deinit { closeImmediately() }

    func close(waitForPeer: Bool = true) {
        guard isOpen else { return }
        var outcome: String?
        defer { closeImmediately(detail: outcome) }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(100))
        closeDeadline = deadline
        do {
            try Task.checkCancellation()
            try AppServerRequestBudget.checkCurrent()
            try sendFrame(AppServerWebSocket.CloseFrame.payload(code: 1000), opcode: 8, waitsForWrite: waitForPeer)
            if waitForPeer {
                if case let .close(frame) = try readMessage(before: deadline) {
                    _ = recordPeerClose(frame)
                    outcome = if case let .invalid(_, detail) = frame {
                        detail
                    } else {
                        "Close reply received"
                    }
                } else {
                    outcome = "Close reply timed out"
                }
            }
        } catch AppServerError.serverConnectionClosed {
            outcome = waitForPeer ? "Transport closed without Close reply" : "Transport closed before sending Close"
        } catch {
            outcome = error.localizedDescription
        }
    }

    func closeImmediately() {
        closeImmediately(recordsEvent: true)
    }

    private func closeImmediately(recordsEvent: Bool = true, detail: String? = nil) {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
        frameReader = AppServerWebSocket.Reader()
        pendingPong = nil
        accountChange = nil
        notifications.removeAll()
        notificationBytes = 0
        if recordsEvent {
            logStorage?.recordConnection(method: "connection/closed", detail: detail.map { LogFields.joined(socketPath, $0) } ?? socketPath, connection: connectionName, status: .information)
        }
    }

    /// 最低版本以握手返回的 userAgent 为准, 本机安装的 CLI 可能是另一个版本
    /// 服务端未提供可解析的版本号时, 握手失败
    @discardableResult
    func initialize(clientName: String, minimumVersion: String, timeout: TimeInterval = 10, title: String? = nil, extensions: [String: Any] = [:]) throws -> String {
        var clientInfo = ["name": clientName, "version": Bundle.main.shortVersionString.flatMap { $0.isEmpty ? nil : $0 } ?? "1.0.0"]
        clientInfo["title"] = title
        var capabilities: [String: Any] = ["experimentalApi": false]
        if !extensions.isEmpty {
            capabilities["extensions"] = extensions
        }
        let result: Initialization = try request("initialize", params: [
            "clientInfo": clientInfo,
            "capabilities": capabilities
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
                closeImmediately()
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
        let parsedObject: Result<[String: Any]?, any Error>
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
        let deadline = min(request.deadline, .now + .milliseconds(20))
        let message = try receive(before: deadline, matchingResponseID: request.id)
        guard ContinuousClock.now < request.deadline else { throw AppServerError.serverTimeout }
        guard let message else { return .waiting }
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
                guard let message = try receive(before: deadline, matchingResponseID: id),
                      let object = try message.parsedObject.get() else { continue }
                if Self.isResponse(object, to: id) {
                    finishResponseLog(token, data: message.data, object: object, method: method, threadID: threadID)
                    return object
                }
                if retainsNotifications {
                    guard notifications.count < 4096, !isBridgeConnection || message.data.count <= maximumMessageSize - notificationBytes else { throw AppServerError.serverConnectionClosed }
                    notifications.append(message.data)
                    notificationBytes += message.data.count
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
        let payload = try AppServerRPC.encode(method: method, id: nil, params: params)
        try sendMessage(payload, method: method, logText: logPayload(payload, method: method))
    }

    func sendResponse(_ response: BridgeJSON, method: String) throws {
        let payload = try response.data()
        try sendMessage(payload, method: method, logText: logPayload(payload, method: method, elicitation: BridgeLogPayload.elicitationResponse(response)))
    }

    private func sendMessage(_ payload: Data, method: String, logText: @autoclosure () -> String) throws {
        do {
            try sendFrame(payload, opcode: 1)
            logStorage?.recordSent(method: method, payload: logText(), connection: connectionName)
        } catch {
            logStorage?.recordSent(method: method, payload: logText(), connection: connectionName, error: error.localizedDescription)
            throw error
        }
    }

    func takeAccountChange() -> AccountChange? {
        defer { accountChange = nil }
        return accountChange
    }

    func nextEvent(waitIfEmpty: Bool = true) throws -> Data? {
        if !notifications.isEmpty {
            let data = notifications.removeFirst()
            notificationBytes -= data.count
            return data
        }
        do {
            return try receive(before: waitIfEmpty ? .now + .milliseconds(50) : nil)?.data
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
        var handshakeFailure: String?
        do {
            let request = Data(text.utf8)
            guard try write(request, before: deadline) == request.count else { throw AppServerError.serverTimeout }
            while !header.suffix(4).elementsEqual(AppServerWebSocket.headerTerminator), header.count < 16384 {
                do {
                    guard try ready(Int16(POLLIN), before: deadline) else { throw AppServerError.serverTimeout }
                    if try readAvailable(1) > 0 {
                        header.append(readBuffer[0])
                    }
                } catch AppServerError.serverConnectionClosed where !header.isEmpty {
                    handshakeFailure = "Incomplete HTTP header before EOF"
                    throw AppServerError.invalidServerResponse
                }
            }
            let expected = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            handshakeFailure = AppServerWebSocket.handshakeFailure(header, expectedAccept: expected)
            guard handshakeFailure == nil else {
                throw AppServerError.invalidServerResponse
            }
            if let token {
                logStorage?.finishRequest(token, response: framePayload(header), connection: connectionName)
            }
        } catch {
            if let token {
                let received = String(data: header, encoding: .utf8) ?? header.base64EncodedString()
                let reason = handshakeFailure ?? error.localizedDescription
                logStorage?.failRequest(token, message: received.isEmpty ? reason : received + "\n" + reason, connection: connectionName)
            }
            throw error
        }
    }

    private func maskedFrame(_ payload: Data, opcode: UInt8) -> Data {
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
        return frame
    }

    private func sendFrame(_ payload: Data, opcode: UInt8, waitsForWrite: Bool = true) throws {
        let frame = maskedFrame(payload, opcode: opcode)
        do {
            guard try flushPong(before: waitsForWrite ? pendingPong?.deadline : nil),
                  try write(frame, before: waitsForWrite ? .now + .seconds(5) : nil) == frame.count else {
                if waitsForWrite {
                    throw AppServerError.serverTimeout
                }
                throw IncompleteCloseWrite()
            }
            if opcode != 1 {
                logStorage?.recordSent(method: controlMethod(opcode), payload: controlPayload(payload, opcode: opcode), connection: connectionName)
            }
        } catch {
            if opcode != 1 {
                logStorage?.recordSent(
                    method: controlMethod(opcode),
                    payload: controlPayload(payload, opcode: opcode),
                    connection: connectionName,
                    error: error.localizedDescription
                )
            }
            if closeDeadline == nil {
                closeImmediately()
            }
            throw error
        }
    }

    private struct IncompleteCloseWrite: LocalizedError {
        var errorDescription: String? {
            "Close frame could not be written without waiting"
        }
    }

    /// 先补齐上次轮询没写完的 Pong 帧, 避免下一帧的字节混入其中
    private func flushPong(before deadline: ContinuousClock.Instant?) throws -> Bool {
        guard let pong = pendingPong else { return true }
        do {
            guard pong.deadline > .now else { throw AppServerError.serverTimeout }
            let count = try write(pong.bytes, before: deadline.map { min($0, pong.deadline) })
            guard count == pong.bytes.count else {
                guard ContinuousClock.now < pong.deadline else { throw AppServerError.serverTimeout }
                pendingPong?.bytes.removeFirst(count)
                return false
            }
            pendingPong = nil
            logStorage?.recordSent(method: "websocket/pong", payload: framePayload(pong.payload), connection: connectionName)
            return true
        } catch {
            pendingPong = nil
            logStorage?.recordSent(method: "websocket/pong", payload: framePayload(pong.payload), connection: connectionName, error: error.localizedDescription)
            throw error
        }
    }

    /// 收到 Close 帧时返回给调用方, 直接读到 EOF 时则报断线, 调用方据此记录原因并关闭连接
    private enum WireMessage {
        case text(Data)
        case close(AppServerWebSocket.CloseFrame)
    }

    private func receive(before deadline: ContinuousClock.Instant?, matchingResponseID: Int? = nil) throws -> IncomingMessage? {
        do {
            switch try readMessage(before: deadline) {
            case let .text(data):
                return incomingMessage(data, matchingResponseID: matchingResponseID)
            case let .close(frame):
                let reply = recordPeerClose(frame)
                let limit = ContinuousClock.now + .milliseconds(100)
                closeDeadline = min(deadline ?? limit, limit)
                try? sendFrame(AppServerWebSocket.CloseFrame.payload(code: reply.code), opcode: 8, waitsForWrite: deadline != nil)
                throw reply.error
            case nil:
                return nil
            }
        } catch {
            closeImmediately()
            throw error
        }
    }

    private func readMessage(before deadline: ContinuousClock.Instant?) throws -> WireMessage? {
        guard try flushPong(before: deadline) else { return nil }
        let sliceEnd = deadline ?? .now + .milliseconds(5)
        repeat {
            try AppServerRequestBudget.checkCurrent()
            let readDeadline = min(sliceEnd, frameReader.deadline ?? sliceEnd)
            let canRead = try deadline == nil || ready(Int16(POLLIN), before: readDeadline)
            if let frameDeadline = frameReader.deadline, ContinuousClock.now >= frameDeadline {
                throw AppServerError.serverTimeout
            }
            guard canRead else { return nil }
            let count = try readAvailable(frameReader.bytesNeeded)
            if count == 0 {
                guard deadline != nil else { return nil }
                continue
            }
            switch try frameReader.consume(readBuffer.prefix(count), maximumMessageSize: maximumMessageSize, discarding: closeDeadline != nil) {
            case let .text(data):
                if closeDeadline == nil {
                    return .text(data)
                }
            case let .control(opcode, payload):
                logStorage?.recordReceived(method: controlMethod(opcode), payload: framePayload(payload), connection: connectionName)
                if opcode == 9 {
                    pendingPong = PendingPong(bytes: maskedFrame(payload, opcode: 10), payload: payload)
                    guard try flushPong(before: deadline) else { return nil }
                }
            case let .close(frame):
                return .close(frame)
            case nil: break
            }
        } while ContinuousClock.now < sliceEnd
        return nil
    }

    private func incomingMessage(_ data: Data, matchingResponseID: Int?) -> IncomingMessage? {
        let parsedObject = Result { try JSONSerialization.jsonObject(with: data) as? [String: Any] }
        let object = try? parsedObject.get()
        if !retainsNotifications, let method = object?["method"] as? String, let change = AccountChange(method: method) {
            accountChange = change.merging(accountChange)
        }
        recordIncoming(data, object: object, matchingResponseID: matchingResponseID)
        // 布尔值不是有效的 RPC 响应 ID, 跳过这类响应以免把它当成推送
        if let object, object["method"] == nil,
           object["result"] != nil || object["error"] != nil, AppServerRPC.isBoolean(object["id"]) {
            return nil
        }
        return IncomingMessage(data: data, parsedObject: parsedObject)
    }

    private func recordPeerClose(_ frame: AppServerWebSocket.CloseFrame) -> (code: UInt16?, error: AppServerError) {
        let code: UInt16?
        let diagnostic: String
        let error: AppServerError
        switch frame {
        case let .received(receivedCode, reason):
            code = receivedCode
            let status = receivedCode.map { "code=\($0)" } ?? "no status code"
            diagnostic = reason.isEmpty || isBridgeConnection ? status : LogFields.joined(status, "reason=\(reason.debugDescription)")
            error = .serverConnectionClosed
        case let .invalid(replyCode, detail):
            code = replyCode
            diagnostic = detail
            error = .invalidServerResponse
        }
        logStorage?.recordReceived(method: "websocket/close", payload: diagnostic, connection: connectionName)
        return (code, error)
    }

    private func controlPayload(_ payload: Data, opcode: UInt8) -> String {
        guard opcode == 8 else { return framePayload(payload) }
        return payload.isEmpty ? "no status code" : "code=\(payload.reduce(UInt16(0)) { ($0 << 8) | UInt16($1) })"
    }

    // MARK: - 消息识别与日志

    private static func isResponse(_ object: [String: Any]?, to id: Int) -> Bool {
        AppServerRPC.integer(object?["id"]) == id && (object?["result"] != nil || object?["error"] != nil)
    }

    /// 推送日志在入队前写一次, 匹配当前请求的响应则更新原来的请求记录
    private func recordIncoming(_ data: Data, object: [String: Any]?, matchingResponseID: Int?) {
        guard let logStorage else { return }
        if let matchingResponseID, Self.isResponse(object, to: matchingResponseID) {
            return
        }
        if !isBridgeConnection, logStorage.privacy.trackThreadsAndCheckRedaction(object) {
            return
        }
        guard shouldRecordIncoming(object) else { return }
        let method = object?["method"] as? String ?? "app-server/message"
        logStorage.recordReceived(method: method, payload: logPayload(data, method: method, elicitation: BridgeLogPayload.elicitationRequest(object)), connection: connectionName)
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

    private func logPayload(_ data: Data, method: String, elicitation: @autoclosure () -> String = "{}") -> String {
        if method == BridgeRPCRequest.Method.elicitation.rawValue {
            return elicitation()
        }
        return isBridgeConnection ? BridgeLogPayload.text(data, method: method) : framePayload(data)
    }

    private func finishResponseLog(_ id: UUID?, data: Data, object: [String: Any], method: String, threadID: String?) {
        guard let logStorage, let id else { return }
        let text = !isBridgeConnection && logStorage.privacy.trackThreadsAndCheckRedaction(object, threadID: threadID, method: method) ? "{}" : logPayload(data, method: method)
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
        let deadline = min(deadline, closeDeadline ?? deadline, exchangeDeadline ?? deadline, AppServerRequestBudget.current?.deadline ?? deadline)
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

    private func readAvailable(_ limit: Int) throws -> Int {
        guard descriptor >= 0 else { throw AppServerError.serverConnectionClosed }
        let count = min(limit, readBuffer.count)
        let size = recv(descriptor, &readBuffer, count, 0)
        if size < 0, errno == EINTR || errno == EAGAIN {
            return 0
        }
        guard size > 0 else { throw AppServerError.serverConnectionClosed }
        return size
    }

    private func writeAvailable(_ data: Data, from offset: Int) throws -> Int {
        let size = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0) }
        if size < 0, errno == EINTR || errno == EAGAIN {
            return 0
        }
        guard size > 0 else { throw AppServerError.serverConnectionClosed }
        return size
    }

    /// 未给截止时间时只尝试一次非阻塞写, 由调用方决定是否保留剩余字节
    private func write(_ data: Data, before deadline: ContinuousClock.Instant?) throws -> Int {
        var offset = 0
        while offset < data.count {
            if let deadline, try !ready(Int16(POLLOUT), before: deadline) {
                break
            }
            offset += try writeAvailable(data, from: offset)
            if deadline == nil {
                break
            }
        }
        return offset
    }

    private struct Initialization: Decodable { let userAgent: String? }
}
