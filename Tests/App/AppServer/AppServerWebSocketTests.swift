import Darwin
import Foundation
import Testing

@Suite(.tags(.integration))
nonisolated struct AppServerWebSocketTests {
    @Test(arguments: ["/", "/rpc"])
    func handshakeEndsExactlyBeforeFirstFrame(path: String) throws {
        let server = try AppServerWebSocketFixture(handshakePath: path, handshakeResponse: { accept in
            var bytes = Data("HTTP/1.1 101 \r\nuPgRaDe: WebSocket\r\nConnection: keep-alive\r\nconnection:\tUPGRADE, , custom-option\r\nsec-websocket-accept: \t\(accept)\t\r\nX-Padding: ".utf8)
            // 让握手结束符刚好落在头部长度上限, 最后一个换行和首帧一起发送, 检查读取边界
            bytes.append(Data(repeating: 255, count: 16384 - bytes.count - 4))
            bytes.append(contentsOf: [13, 10, 13])
            return bytes
        }, handler: { peer in
            try peer.sendBytes(Data([10, 0x81, 2, 123, 125]))
            try peer.expectEOF()
        })
        defer { server.close() }
        let session = try AppServerSession(socketURL: server.url, handshakePath: path == "/" ? "/" : "/rpc", logStorage: nil)
        defer { session.closeImmediately() }
        #expect(try session.nextEvent() == Data("{}".utf8))
        session.closeImmediately()
        try server.finish()
    }

    @Test(arguments: ["status", "upgrade", "connection", "invalid option", "non-ASCII option", "accept elsewhere", "wrong accept", "duplicate accept", "extension", "subprotocol", "limit", "truncated"])
    @concurrent
    func rejectsHandshakeBeforeSendingFrames(problem: String) async throws {
        let server = try AppServerWebSocketFixture(handshakeResponse: { accept in
            var fields = ["HTTP/1.1 101 OK", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Accept: \(accept)"]
            switch problem {
            case "status": fields[0] = "HTTP/1.1 200 OK"
            case "upgrade": fields[1] = "Upgrade: not-websocket"
            case "connection": fields[2] = "Connection: keep-alive, upgraded"
            case "invalid option": fields[2] = "Connection: Upgrade, two words"
            case "non-ASCII option": fields.append("Connection: 选项")
            case "accept elsewhere": fields[3] = "X-Other: \(accept)"
            case "wrong accept": fields[3] += "0"
            case "duplicate accept": fields.append(fields[3])
            case "extension": fields.append("Sec-WebSocket-Extensions: permessage-deflate")
            case "subprotocol": fields.append("Sec-WebSocket-Protocol: json")
            case "limit":
                let prefix = Data((fields.joined(separator: "\r\n") + "\r\nX-Padding: ").utf8)
                return prefix + Data(repeating: 65, count: 16384 - prefix.count)
            default: return Data((fields.joined(separator: "\r\n") + "\r\n").utf8)
            }
            return Data((fields.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        }, handler: { peer in
            if problem == "truncated" {
                _ = shutdown(peer.descriptor, SHUT_WR)
            }
            try peer.expectEOF()
        })
        defer { server.close() }
        let startup = AppServerStartup(socketURL: server.url, environment: [:], installations: .init(standalonePath: nil, bundledPath: nil))
        do {
            try await startup.ensureStarted()
            Issue.record("Invalid handshake accepted")
        } catch AppServerError.invalidServerResponse {}
        try server.finish()
    }

    @Test func handshakeHonorsRequestBudgetWhilePeerIsSilent() throws {
        #expect(!Thread.isMainThread)
        let server = try AppServerWebSocketFixture(handshakeResponse: { _ in Data("HTTP/1.1 ".utf8) }, handler: { peer in
            try peer.expectEOF()
        })
        defer { server.close() }
        let started = ContinuousClock.now
        let budget = AppServerRequestBudget(deadline: Date().addingTimeInterval(0.5))
        do {
            _ = try AppServerRequestBudget.$current.withValue(budget) {
                try AppServerSession(socketURL: server.url, logStorage: nil)
            }
            Issue.record("Expected handshake timeout")
        } catch AppServerError.serverTimeout {}
        let elapsed = started.duration(to: .now)
        #expect(elapsed >= .milliseconds(400) && elapsed < .seconds(1))
        try server.finish()
    }

    // MARK: - 分段读取与请求时限

    @Test(arguments: ["header", "extended length", "payload", "continuation"])
    func partialMessageLetsAnotherConnectionAnswerApprovalBeforeItResumes(boundary: String) throws {
        let event = try JSONSerialization.data(withJSONObject: ["method": "item/started", "params": ["text": String(repeating: "x", count: 140)]])
        let frame: Data
        let offset: Int
        if boundary == "continuation" {
            frame = Data([0x01, 1]) + event.prefix(1) + Data([0x80, 126, 0, UInt8(event.count - 1)]) + event.dropFirst()
            offset = 3
        } else {
            frame = Data([0x81, 126, 0, UInt8(event.count)]) + event
            offset = switch boundary {
            case "header": 1
            case "extended length": 3
            default: 12
            }
        }
        let partialSent = DispatchSemaphore(value: 0)
        let answered = DispatchSemaphore(value: 0)
        let slowServer = try AppServerWebSocketFixture { peer in
            try peer.sendBytes(frame.prefix(offset))
            partialSent.signal()
            // 等另一条连接答完审批才发剩余字节, 如果读取半帧时一直阻塞, 两边就会相互等待
            try #require(answered.wait(timeout: .now() + 3) == .success)
            let probe = try peer.readMessage()
            try peer.sendBytes(frame.dropFirst(offset))
            try peer.reply(to: probe, result: ["ok": true])
            try peer.expectEOF()
        }
        defer { slowServer.close() }
        let method = "item/commandExecution/requestApproval"
        let approval = try JSONSerialization.data(withJSONObject: ["id": 7, "method": method, "params": ["threadId": "other", "turnId": "turn", "itemId": "command"]])
        let approvalSent = DispatchSemaphore(value: 0)
        let fastServer = try AppServerWebSocketFixture { peer in
            try peer.sendRaw(approval)
            approvalSent.signal()
            let reply = try JSONDecoder().decode(BridgeJSON.self, from: peer.readPayload(opcode: 1))
            try #require(reply == ["id": .integer(7), "result": ["decision": "decline"]])
            answered.signal()
            try peer.expectEOF()
        }
        defer { fastServer.close() }
        let slow = try AppServerSession(socketURL: slowServer.url, logStorage: nil, connectionName: "bridge")
        defer { slow.closeImmediately() }
        let fast = try AppServerSession(socketURL: fastServer.url, logStorage: nil, connectionName: "bridge")
        defer { fast.closeImmediately() }
        try #require(partialSent.wait(timeout: .now() + 2) == .success && approvalSent.wait(timeout: .now() + 2) == .success)
        #expect(try slow.nextEvent(waitIfEmpty: false) == nil)
        let deadline = ContinuousClock.now + .seconds(1)
        var received: Data?
        repeat {
            received = try fast.nextEvent(waitIfEmpty: false)
        } while received == nil && deadline > .now
        try #require(received == approval)
        let approvalReply: BridgeJSON = ["id": .integer(7), "result": ["decision": "decline"]]
        try fast.sendMessage(approvalReply.data(), method: method, logText: "")
        let response: [String: Bool] = try slow.request("probe")
        #expect(response["ok"] == true)
        #expect(try slow.nextEvent(waitIfEmpty: false) == event)
        #expect(try slow.nextEvent(waitIfEmpty: false) == nil)
        slow.closeImmediately()
        fast.closeImmediately()
        try slowServer.finish()
        try fastServer.finish()
    }

    @Test(arguments: [true, false])
    func pollingYieldsUntilTheRestOfTheFrameArrives(isResponse: Bool) throws {
        let partialSent = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let complete = DispatchSemaphore(value: 0)
        let event = Data(#"{"method":"item/started"}"#.utf8)
        let server = try AppServerWebSocketFixture { peer in
            let request = try peer.readMessage()
            let payload = isResponse ? try JSONSerialization.data(withJSONObject: ["id": request["id"] as Any, "result": true]) : event
            let frame = Data([0x81, UInt8(payload.count)]) + payload
            try peer.sendBytes(frame.dropLast())
            partialSent.signal()
            _ = resume.wait(timeout: .now() + 1)
            try peer.sendBytes(frame.suffix(1))
            complete.signal()
            try peer.expectEOF()
        }
        defer { server.close() }
        let session = try AppServerSession(socketURL: server.url, logStorage: nil)
        defer { session.closeImmediately() }
        let request = try session.beginRequest("probe", params: [:])
        try #require(partialSent.wait(timeout: .now() + 2) == .success)
        let started = ContinuousClock.now
        if isResponse {
            guard case .waiting = try session.poll(request) else {
                Issue.record("poll waited for the tail of the frame")
                return
            }
        } else {
            try #require(try session.nextEvent() == nil)
        }
        #expect(started.duration(to: .now) < .milliseconds(300))
        resume.signal()
        try #require(complete.wait(timeout: .now() + 2) == .success)
        if isResponse {
            guard case let .response(result) = try session.poll(request) else {
                Issue.record("Expected the completed response")
                return
            }
            #expect(result["result"] as? Bool == true)
        } else {
            #expect(try session.nextEvent() == event)
        }
        session.closeImmediately()
        try server.finish()
    }

    @Test func partialResponseCannotExtendThePendingRequestDeadline() throws {
        let partialSent = DispatchSemaphore(value: 0)
        let polling = DispatchSemaphore(value: 0)
        let complete = DispatchSemaphore(value: 0)
        let server = try AppServerWebSocketFixture { peer in
            let request = try peer.readMessage()
            let payload = try JSONSerialization.data(withJSONObject: ["id": request["id"] as Any, "result": true])
            let frame = Data([0x81, UInt8(payload.count)]) + payload
            try peer.sendBytes(frame.dropLast())
            partialSent.signal()
            try #require(polling.wait(timeout: .now() + 2) == .success)
            Thread.sleep(forTimeInterval: 0.15)
            try peer.sendBytes(frame.suffix(1))
            complete.signal()
            try peer.expectEOF()
        }
        defer { server.close() }
        let session = try AppServerSession(socketURL: server.url, logStorage: nil)
        defer { session.closeImmediately() }
        let sent = try session.beginRequest("probe", params: [:])
        try #require(partialSent.wait(timeout: .now() + 2) == .success)
        let pending = AppServerSession.PendingRequest(id: sent.id, logID: sent.logID, threadID: sent.threadID, method: sent.method, deadline: .now + .milliseconds(60))
        polling.signal()
        do {
            while case .waiting = try session.poll(pending) {}
            Issue.record("Accepted a response after its request deadline")
        } catch AppServerError.serverTimeout {}
        try #require(complete.wait(timeout: .now() + 2) == .success)
        session.closeImmediately()
        try server.finish()
    }

    // MARK: - 关闭握手与控制帧

    struct PeerCloseCase: Sendable {
        let input: [UInt8]
        let reply: [UInt8]
        let isValid: Bool
    }

    @Test(arguments: [
        PeerCloseCase(input: [], reply: [], isValid: true),
        .init(input: [3, 232], reply: [3, 232], isValid: true),
        .init(input: [3, 234], reply: [3, 234], isValid: true),
        .init(input: [3, 239], reply: [3, 239], isValid: true),
        .init(input: [3, 244] + Array("重启\n".utf8), reply: [3, 244], isValid: true),
        .init(input: [15, 164], reply: [15, 164], isValid: true),
        .init(input: [3], reply: [3, 234], isValid: false),
        .init(input: [3, 237], reply: [3, 234], isValid: false),
        .init(input: [3, 242], reply: [3, 234], isValid: false),
        .init(input: [3, 232, 255], reply: [3, 239], isValid: false)
    ])
    func peerCloseInterruptsFragmentAndRepliesOnce(example: PeerCloseCase) throws {
        let server = try AppServerWebSocketFixture { peer in
            _ = try peer.readMessage()
            try peer.sendRaw(Data("{".utf8), final: false)
            try peer.sendRaw(Data(example.input), opcode: 8)
            #expect(try peer.readPayload(opcode: 8) == Data(example.reply))
            try peer.expectEOF()
        }
        defer { server.close() }
        let session = try AppServerSession(socketURL: server.url, logStorage: nil)
        do {
            let _: Int = try session.request("pending")
            Issue.record("Unexpected RPC success")
        } catch AppServerError.invalidServerResponse {
            #expect(!example.isValid)
        } catch AppServerError.serverConnectionClosed {
            #expect(example.isValid)
        }
        #expect(!session.isOpen)
        session.close()
        try server.finish()
    }

    @Test(arguments: ["fragmented", "extended length", "masked"])
    func rejectsInvalidCloseHeaderWithoutWaitingForPayload(kind: String) throws {
        let server = try AppServerWebSocketFixture { peer in
            try peer.sendBytes(Data(kind == "fragmented" ? [8, 0] : kind == "masked" ? [0x88, 128] : [0x88, 126]))
            #expect(try peer.readPayload(opcode: 8) == Data([3, 234]))
            try peer.expectEOF()
        }
        defer { server.close() }
        let session = try AppServerSession(socketURL: server.url, logStorage: nil)
        do {
            _ = try session.nextEvent()
            Issue.record("Expected invalid close header")
        } catch AppServerError.invalidServerResponse {}
        #expect(!session.isOpen)
        try server.finish()
    }

    @Test(arguments: [AppServerLogPolicy.monitoring, .bridge], [true, false])
    @concurrent
    func logsPeerCloseOnceUsingExplicitPolicy(policy: AppServerLogPolicy, initiatedLocally: Bool) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let storage = AppServerLogStore(directoryURL: directory.url)
        defer { await #expect(throws: Never.self) { try await storage.close() } }
        let reason = "restarting\nsoon"
        let server = try AppServerWebSocketFixture { peer in
            if initiatedLocally {
                #expect(try peer.readPayload(opcode: 8) == Data([3, 232]))
            }
            try peer.sendRaw(Data([3, 244]) + Data(reason.utf8), opcode: 8)
            if !initiatedLocally {
                #expect(try peer.readPayload(opcode: 8) == Data([3, 244]))
            }
            try peer.expectEOF()
        }
        defer { server.close() }
        let label = policy == .bridge ? "renamed" : "bridge"
        let session = try AppServerSession(socketURL: server.url, logStorage: storage, connectionName: label, logPolicy: policy)
        if !initiatedLocally {
            do {
                _ = try session.nextEvent()
                Issue.record("Expected peer to close the connection")
            } catch AppServerError.serverConnectionClosed {}
        }
        session.close()
        session.close()
        try server.finish()
        let entries = try await storage.page().entries
        let frames = entries.filter { $0.method == "websocket/close" }
        #expect(frames.count == 2)
        let incoming = try #require(frames.first(where: \.isReceived)?.detail)
        #expect(incoming.contains("code=1012"))
        #expect(!incoming.contains("\n"))
        #expect(incoming.contains("restarting") == (policy == .monitoring))
        #expect(frames.allSatisfy { $0.connection == label })
        let closed = entries.filter { $0.method == "connection/closed" }
        #expect(closed.map(\.detail) == [initiatedLocally ? LogFields.joined(server.url.path, "Close reply received") : server.url.path])
    }

    @Test(arguments: [true, false])
    @concurrent
    func localCloseAfterPeerExitRecordsTheFailedWrite(waitForPeer: Bool) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let storage = AppServerLogStore(directoryURL: directory.url)
        defer { await #expect(throws: Never.self) { try await storage.close() } }
        let server = try AppServerWebSocketFixture { _ in }
        defer { server.close() }
        let session = try AppServerSession(socketURL: server.url, logStorage: storage, connectionName: "account")
        try server.finish()
        session.close(waitForPeer: waitForPeer)
        session.closeImmediately()
        #expect(!session.isOpen)
        let entries = try await storage.page().entries
        let frames = entries.filter { $0.method == "websocket/close" }
        #expect(frames.map(\.source) == [.sent])
        #expect(frames.first?.status == .failure)
        let outcome = waitForPeer ? "Transport closed without Close reply" : "Transport closed before sending Close"
        #expect(entries.filter { $0.method == "connection/closed" }.map(\.detail) == [LogFields.joined(server.url.path, outcome)])
    }

    @Test(arguments: [true, false])
    func closeHandlesQueuedPingOnlyWhileWaiting(waitForPeer: Bool) throws {
        let pingQueued = DispatchSemaphore(value: 0)
        let server = try AppServerWebSocketFixture { peer in
            try peer.send(["method": "ignored"])
            try peer.sendRaw(Data([42]), opcode: 9)
            pingQueued.signal()
            #expect(try peer.readPayload(opcode: 8) == Data([3, 232]))
            if waitForPeer {
                #expect(try peer.readPayload(opcode: 10) == Data([42]))
                try peer.sendRaw(Data([3, 233]), opcode: 8)
            }
            try peer.expectEOF()
        }
        defer { server.close() }
        let session = try AppServerSession(socketURL: server.url, logStorage: nil)
        try #require(pingQueued.wait(timeout: .now() + 2) == .success)
        session.close(waitForPeer: waitForPeer)
        #expect(!session.isOpen)
        try server.finish()
    }

    @Test @concurrent func closeLimitsEachDiscardedMessageAcrossFragments() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let storage = AppServerLogStore(directoryURL: directory.url)
        defer { await #expect(throws: Never.self) { try await storage.close() } }
        let limit = 128 * 1024
        let server = try AppServerWebSocketFixture { peer in
            let largeFragment = Data(repeating: 32, count: limit - 4)
            try peer.sendRaw(largeFragment, final: false)
            try peer.sendRaw(Data("5678".utf8), opcode: 0)
            try peer.sendRaw(Data("12345".utf8), final: false)
            try peer.sendRaw(Data([42]), opcode: 9)
            try peer.sendHeader(length: UInt64(largeFragment.count), opcode: 0)
            #expect(try peer.readPayload(opcode: 8) == Data([3, 232]))
            #expect(try peer.readPayload(opcode: 10) == Data([42]))
            try peer.expectEOF()
        }
        defer { server.close() }
        let session = try AppServerSession(socketURL: server.url, logStorage: storage, maximumMessageSize: limit)
        session.close()
        try server.finish()
        let entries = try await storage.page().entries
        let detail = try #require(entries.first { $0.method == "connection/closed" }?.detail)
        #expect(detail.contains(AppServerError.messageTooLarge(bytes: UInt64(limit + 1), limit: limit).localizedDescription))
    }

    @Test(arguments: ["eof", "silent", "immediate", "cancelled", "expired"])
    func localShutdown(mode: String) throws {
        let aborts = ["immediate", "cancelled", "expired"].contains(mode)
        let server = try AppServerWebSocketFixture { peer in
            if aborts {
                try peer.expectEOF()
                return
            }
            #expect(try peer.readPayload(opcode: 8) == Data([3, 232]))
            if mode == "silent" {
                try peer.expectEOF()
            }
        }
        defer { server.close() }
        let session = try AppServerSession(socketURL: server.url, logStorage: nil)
        let started = ContinuousClock.now
        switch mode {
        case "immediate": session.closeImmediately()
        case "expired":
            AppServerRequestBudget.$current.withValue(.init(deadline: .distantPast)) { session.close(waitForPeer: false) }
        case "cancelled":
            withUnsafeCurrentTask { $0?.cancel() }
            session.close()
        default: session.close()
        }
        let elapsed = started.duration(to: .now)
        if mode == "silent" {
            #expect(elapsed >= .milliseconds(75))
        }
        #expect(elapsed < .milliseconds(750))
        #expect(!session.isOpen)
        session.close()
        session.closeImmediately()
        try server.finish()
    }
}
