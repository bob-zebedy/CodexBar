import Foundation
import os
import Testing

@Suite(.tags(.integration))
struct BridgeControlConnectionTests {
    @Test(arguments: [false, true])
    func historyOutageOnlyDelaysEventsForItsOwnThread(overflow: Bool) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let logs = AppServerLogStore(directoryURL: directory.url)
        let unavailable = OSAllocatedUnfairLock(initialState: true)
        let blocked = OSAllocatedUnfairLock(initialState: BridgeTurnKey(task: "", turn: ""))
        let upstream = BridgeFixture { method, params in
            if method == "thread/turns/list", params["threadId"].text == blocked.withLock({ $0.task }), unavailable.withLock({ $0 }) {
                throw AppServerError.serverTimeout
            }
        }
        let finished = DispatchSemaphore(value: 0)
        defer { finished.signal() }
        let server = try AppServerWebSocketFixture { peer in
            try Self.sendInterleavedEvents(peer, upstream: upstream, blocked: blocked, workspace: directory.url.path, overflow: overflow)
            _ = finished.wait(timeout: .now() + 5)
        }
        defer { server.close() }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { purpose in
            if purpose == .history {
                return upstream
            }
            return try BridgeControlConnection(socket: server.url, purpose: purpose, logs: logs)
        }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "client", permissions: .init(sandbox: .workspaceWrite)).id
        func start(_ id: String) async throws -> BridgeJSON {
            try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "run", "operationId": .string(id)], configurationID: owner)
        }
        let a = try await start("A")
        _ = try await start("B")
        let key = try BridgeTurnKey(task: a.required("taskId"), turn: a.required("turnId"))
        let received = try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) {
            _ = await runtime.pollAndReconcile()
            return await runtime.requests.hasPending(in: key)
        }
        try #require(received)
        let b = blocked.withLock { $0 }
        #expect(await !runtime.requests.hasPending(in: b))
        let approval = try #require(await runtime.requests.forTurn(key).first?.id)
        _ = try await runtime.respond(["taskId": a["taskId"], "requestId": .string(approval)], configurationID: owner, response: ["action": "decline"])
        unavailable.withLock { $0 = false }
        if overflow {
            let rebuilt = try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) {
                _ = await runtime.pollAndReconcile()
                return await (try? runtime.taskRecord(for: b.task))?.latestTurnID == b.turn
            }
            #expect(rebuilt)
        } else {
            let recovered = try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) {
                _ = await runtime.pollAndReconcile()
                return await runtime.requests.hasPending(in: b)
            }
            try #require(recovered)
            #expect(await runtime.buffers[b.turn]?.events.map { $0["type"] } == ["turn_started", "item/started", "approval_requested"])
            let request = try #require(await runtime.requests.forTurn(b).first?.id)
            _ = try await runtime.respond(["taskId": .string(b.task), "requestId": .string(request)], configurationID: owner, response: ["action": "decline"])
        }
        finished.signal()
        try server.finish()
        await runtime.shutdown()
        try await logs.close()
    }

    private nonisolated static func sendInterleavedEvents(
        _ peer: AppServerWebSocketFixture.Peer, upstream: BridgeFixture, blocked: OSAllocatedUnfairLock<BridgeTurnKey>, workspace: String, overflow: Bool
    ) throws {
        try peer.completeInitialization()
        var tasks: [BridgeTurnKey] = []
        for _ in 0 ..< 4 {
            let request = try JSONDecoder().decode(BridgeJSON.self, from: peer.readPayload(opcode: 1))
            let method = try request.required("method")
            let params = request["params"]
            let result = try upstream.call(method, #require(params.fields))
            if method == "turn/start" {
                try tasks.append(BridgeTurnKey(task: params.required("threadId"), turn: result["turn"].required("id")))
            }
            try peer.sendRaw(BridgeJSON.object(["id": request["id"], "result": result]).data())
        }
        try #require(tasks.count == 2)
        let other = tasks[1].task
        let next = try upstream.call("turn/start", ["threadId": .string(other)])["turn"].required("id")
        let key = BridgeTurnKey(task: other, turn: next)
        blocked.withLock { $0 = key }
        try peer.send(["method": "turn/started", "params": ["threadId": other, "turn": ["id": next]]])
        for index in 0 ..< (overflow ? 64 : 1) {
            try peer.send(["method": "item/started", "params": ["threadId": other, "turnId": next, "item": ["type": "commandExecution", "id": "item-\(index)"]]])
        }
        for (id, task) in [(22, key), (11, tasks[0])] {
            try peer.send(["id": id, "method": "item/commandExecution/requestApproval", "params": [
                "threadId": task.task, "turnId": task.turn, "itemId": "command", "command": "pwd", "cwd": workspace
            ]])
        }
        for expected in overflow ? [22, 11] : [11, 22] {
            let response = try JSONDecoder().decode(BridgeJSON.self, from: peer.readPayload(opcode: 1))
            #expect(response == ["id": .integer(expected), "result": ["decision": "decline"]])
        }
    }

    @Test func sendsOriginalRPCParameterBytesAndMatchesOnlyNumericHandshakeID() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let logs = AppServerLogStore(directoryURL: directory.url)
        let params: [String: BridgeJSON] = [
            "threadId": "t", "文字": "路径/🙂\n", "empty": [:],
            "values": [.null, .bool(true), .integer(Int.max), .number(-0.0), .number(1e-7)]
        ]
        let legacy = try #require(JSONSerialization.jsonObject(with: BridgeJSON.object(params).data()) as? [String: Any])
        let expected = try AppServerRPC.encode(method: "probe", id: 2, params: legacy)
        let server = try AppServerWebSocketFixture { peer in
            let handshake = try peer.readMessage()
            try peer.send(["id": true, "result": ["userAgent": "invalid"]])
            try peer.reply(to: handshake, result: ["userAgent": "codex/0.162.0"])
            #expect(try peer.readMessage()["method"] as? String == "initialized")
            #expect(try peer.readPayload(opcode: 1) == expected)
            try peer.send(["id": 2, "result": ["ok": true]])
        }
        defer { server.close() }
        let bridge = try BridgeControlConnection(socket: server.url, purpose: .history, logs: logs)
        defer { bridge.close() }
        #expect(throws: EncodingError.self) { try bridge.call("probe", ["invalid": .number(.infinity)]) }
        #expect(try bridge.call("probe", params) == ["ok": .bool(true)])
        try server.finish()
        try await logs.close()
    }

    @Test func turnLookupsUseOneHistoryConnectionPerScanAndHonorCallerBudget() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let connections = OSAllocatedUnfairLock(initialState: 0)
        let cancelsDuringRead = OSAllocatedUnfairLock(initialState: false)
        let upstream = BridgeFixture { _, _ in
            if cancelsDuringRead.withLock({ $0 }) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { purpose in
            #expect(purpose == .history)
            connections.withLock { $0 += 1 }
            return upstream
        }
        let oldest = try upstream.call("turn/start", ["threadId": "t"])["turn"]["id"]
        let middle = try upstream.call("turn/start", ["threadId": "t"])["turn"]["id"]
        let newest = try upstream.call("turn/start", ["threadId": "t"])["turn"]["id"]
        let id = try #require(oldest.text)
        #expect(try await runtime.readTurn(in: "t")?["id"] == newest)
        #expect(try await runtime.readTurn(in: "t", .matching(id))?["id"] == oldest)
        #expect(try await runtime.readTurn(in: "t", .following(id))?["id"] == middle)
        let expired = AppServerRequestBudget(deadline: .distantPast)
        await AppServerRequestBudget.$current.withValue(expired) {
            await #expect(throws: BridgeRuntime.TurnHistoryReadError.self) { try await runtime.readTurn(in: "t") }
        }
        let record = BridgeTaskRecord(id: "t", configurationID: UUID(), workspace: directory.url.path, title: "")
        let history = try await AppServerRequestBudget.$current.withValue(expired) {
            try await runtime.recoverHistoryIfNeeded(record: record, turn: id, state: .completed, knownEntry: nil)
        }
        guard case .retry = history else {
            Issue.record("Expired history budget should defer the item scan")
            return
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runtime.readTurn(in: "t")
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(connections.withLock { $0 } == 3)
        #expect(upstream.turnPageReads == 7)
        cancelsDuringRead.withLock { $0 = true }
        let inFlight = Task { try await runtime.readTurn(in: "t") }
        await #expect(throws: CancellationError.self) { try await inFlight.value }
        #expect(connections.withLock { $0 } == 4 && upstream.turnPageReads == 8)
    }

    @Test func logsWireMessagesAndShortensOnlyConversationText() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let logs = AppServerLogStore(directoryURL: directory.url)
        let prefix = String(repeating: "字", count: BridgeLogPayload.characterLimit)
        let prompt = prefix + "用户输入的末尾"
        let answer = prefix + "助手回复的末尾"
        let summary = prefix + "…"
        let output = String(repeating: "x", count: 150 * 1024)
        let question = BridgeRPCRequest.Method.userInput
        let unknown = "example/customRequest"
        let threadReply = #"{"id":2,"result":{"thread":{"id":"t","threadSource":"codexbar_bridge","preview":"","turns":[]},"cwd":"/workspace","extra":null}}"#
        let turnReply = #"{"id":3, "result":{"turn":{"id":"turn","items":[{"text":"\#(answer)","type":"agentMessage","id":"a"}]}}}"#
        let delta = #"{"method":"item/commandExecution/outputDelta","params":{"delta":"\#(output)","unknownNumber":1.234567890123456789e+20}}"#
        let ask = #"{"id":"q","method":"item/tool/requestUserInput","params":{"questions":[{"id":"one","question":"Short?"}]}}"#
        let unsupported = #"{"id":22,"method":"example/customRequest","params":{"text":"\#(prompt)"}}"#
        let failure = #"{"id":4,"error":{"code":-32602, "message":"\#(answer)","data":{"text":"\#(prompt)"}}}"#
        let sent = OSAllocatedUnfairLock(initialState: [String]())
        let server = try AppServerWebSocketFixture { peer in
            func read() throws -> String {
                let payload = try peer.readPayload(opcode: 1)
                let raw = try #require(String(data: payload, encoding: .utf8))
                sent.withLock { $0.append(raw) }
                return raw
            }
            let handshake = try peer.readMessage()
            let capabilities: NSDictionary = ["experimentalApi": false, "extensions": ["openai/form": [:], "openai/elicitation": ["form": [:]], "openai/standard-form-input": [:]]]
            #expect((handshake["params"] as? [String: Any])?["capabilities"] as? NSDictionary == capabilities)
            try peer.reply(to: handshake, result: ["userAgent": "codex/0.162.0"])
            #expect(try peer.readMessage()["method"] as? String == "initialized")
            _ = try read()
            try peer.sendRaw(Data(threadReply.utf8))
            let input = try read()
            #expect(input.contains(prompt))
            for message in [delta, ask, unsupported, turnReply] {
                try peer.sendRaw(Data(message.utf8))
            }
            let reply = try read()
            #expect(reply.contains(prompt))
            _ = try read()
            _ = try read()
            try peer.sendRaw(Data(failure.utf8))
        }
        defer { server.close() }
        let bridge = try BridgeControlConnection(socket: server.url, purpose: .live([.standardInput, .legacyForm, .openAIForm]), logs: logs)
        defer { bridge.close() }
        #expect(try bridge.call("thread/start", ["cwd": "/workspace", "approvalPolicy": "on-request"])["thread"]["id"] == "t")
        let input: BridgeJSON = [["type": "text", "text": .string(prompt)], ["type": "mention", "name": .string(prompt)]]
        let turn = try bridge.call("turn/start", ["threadId": "t", "input": input])
        #expect(turn["turn"]["items"].elements.first?["text"].text == answer)
        #expect(try bridge.pollEvent()?["params"]["delta"].text == output)
        let form = try #require(try bridge.pollEvent())
        try bridge.answer(question, id: form["id"], result: ["answers": ["one": ["answers": [.string(prompt)]]]])
        let other = try #require(try bridge.pollEvent())
        try bridge.reject(unknown, id: other["id"])
        #expect(throws: AppServerError.self) { try bridge.call("turn/steer", ["input": input]) }
        try server.finish()
        bridge.close()
        try await logs.close()

        let reopened = AppServerLogStore(directoryURL: directory.url)
        defer { await #expect(throws: Never.self) { try await reopened.close() } }
        let rows = try await reopened.page().entries
        func row(_ name: String, _ source: AppServerLogEntry.Source) throws -> AppServerLogEntry {
            let matches = rows.filter { $0.connection == "bridge" && $0.method == name && $0.source == source }
            try #require(matches.count == 1)
            return matches[0]
        }
        let frames = sent.withLock { $0 }
        try #require(frames.count == 5)
        let start = try row("thread/start", .request)
        #expect(start.request == frames[0] && start.detail == threadReply)
        let run = try row("turn/start", .request)
        // mention.name 与提示正文恰好相同, 日志只能缩短正文字段
        let expectedInput = frames[1].replacingOccurrences(of: #""text":"\#(prompt)""#, with: #""text":"\#(summary)""#)
        #expect(run.request == expectedInput && run.detail == turnReply.replacingOccurrences(of: answer, with: summary))
        #expect(try row("item/commandExecution/outputDelta", .received).detail == delta)
        #expect(try row(question.rawValue, .received).detail == ask)
        #expect(try row(question.rawValue, .sent).request == frames[2].replacingOccurrences(of: prompt, with: summary))
        #expect(try row(unknown, .received).detail == unsupported)
        #expect(try row(unknown, .sent).request == frames[3])
        let failed = try row("turn/steer", .request)
        #expect(failed.status == .failure && failed.detail == failure)
    }

    @Test(arguments: [BridgeConnectionPurpose.live([]), .history])
    func logsOtherDeltasAndOnlyQueuesNotificationsForLiveConnections(_ purpose: BridgeConnectionPurpose) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let logs = AppServerLogStore(directoryURL: directory.url)
        defer { await #expect(throws: Never.self) { try await logs.close() } }
        let replyMethod = "item/agentMessage/delta"
        let item: [String: BridgeJSON] = ["threadId": "t", "turnId": "turn", "itemId": "item", "delta": "fragment"]
        let retained: [(String, BridgeJSON)] = [
            ("item/commandExecution/outputDelta", .object(item)),
            ("item/reasoning/summaryTextDelta", .object(item.merging(["summaryIndex": .integer(0)]) { _, new in new })),
            ("item/reasoning/textDelta", .object(item.merging(["contentIndex": .integer(0)]) { _, new in new }))
        ]
        let messages: [BridgeJSON] = ([(replyMethod, .object(item))] + retained).map { method, params in
            ["method": .string(method), "params": params]
        }
        let server = try AppServerWebSocketFixture { peer in
            try peer.completeInitialization()
            let request = try peer.readMessage()
            #expect(request["method"] as? String == "thread/items/list")
            for message in messages {
                try peer.sendRaw(message.data())
            }
            try peer.reply(to: request, result: ["data": [], "nextCursor": NSNull()])
            try peer.send(["method": "turn/completed", "params": ["threadId": "t"]])
        }
        defer { server.close() }
        let bridge = try BridgeControlConnection(socket: server.url, purpose: purpose, logs: logs)
        defer { bridge.close() }
        #expect(try bridge.call("thread/items/list", ["threadId": "t", "turnId": "turn"]) == ["data": [], "nextCursor": .null])
        if purpose != .history {
            for message in messages {
                #expect(try bridge.pollEvent() == message)
            }
        }
        // 历史连接不缓存分页响应之前的通知, 下一次轮询应直接读到响应后的 turn/completed
        let deadline = ContinuousClock.now + .seconds(3)
        var event = try bridge.pollEvent()
        while event == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            event = try bridge.pollEvent()
        }
        #expect(event?["method"] == "turn/completed")
        try server.finish()
        let loggedMethods = try await Set(logs.page().entries.compactMap(\.method))
        #expect(!loggedMethods.contains(replyMethod))
        #expect(loggedMethods.isSuperset(of: retained.map(\.0)))
    }

    @Test func logsOnlyElicitationMetadataWhileDeliveringTheFullFormAndAnswer() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let logs = AppServerLogStore(directoryURL: directory.url)
        defer { await #expect(throws: Never.self) { try await logs.close() } }
        let method = BridgeRPCRequest.Method.elicitation
        let request: BridgeJSON = ["id": "q", "method": .string(method.rawValue), "params": [
            "threadId": "t", "mode": "form", "requestedSchema": ["properties": ["token": ["default": "private"]]]
        ]]
        let result: BridgeJSON = ["action": "accept", "content": ["token": "secret"], "_meta": ["persist": "session"]]
        let server = try AppServerWebSocketFixture { peer in
            let initialize = try peer.readMessage()
            try peer.sendRaw(request.data())
            try peer.reply(to: initialize, result: ["userAgent": "codex/0.162.0"])
            #expect(try peer.readMessage()["method"] as? String == "initialized")
            let response = try JSONDecoder().decode(BridgeJSON.self, from: peer.readPayload(opcode: 1))
            #expect(response == ["id": "q", "result": result])
        }
        defer { server.close() }
        let bridge = try BridgeControlConnection(socket: server.url, purpose: .live(.standardInput), logs: logs)
        defer { bridge.closeImmediately() }
        let received = try #require(try bridge.pollEvent())
        #expect(received == request)
        try bridge.answer(method, id: received["id"], result: result)
        try server.finish()
        let rows = try await logs.page().entries.filter { $0.method == method.rawValue }
        #expect(rows.count == 2)
        #expect(rows.first { $0.source == .received }?.detail == #"{"id":"q","method":"mcpServer/elicitation/request","params":{"mode":"form","threadId":"t"}}"#)
        #expect(rows.first { $0.source == .sent }?.request == #"{"id":"q","result":{"_meta":{"persist":"session"},"action":"accept"}}"#)
    }

    @Test func preservesHistoryFieldsWhenShorteningConversationText() throws {
        let first = String(repeating: "a", count: BridgeLogPayload.characterLimit)
        let full = first + "more"
        let item = #"{"type":"userMessage","content":[{"type":"text","text":"\#(full)"},{"type":"image","url":"\#(full)"}]}"#
        let reply = #"{"id":42, "result":{"data":[{"item":\#(item),"extra":{"items":[\#(item)]}}],"nextCursor":"\#(full)"}}"#
        let original = #""text":"\#(full)""#
        var expected = reply
        try expected.replaceSubrange(#require(expected.range(of: original)), with: #""text":"\#(first)…""#)
        let framed = Data(("skip" + reply).utf8)
        #expect(BridgeLogPayload.text(framed.dropFirst(4), method: "thread/items/list") == expected)
    }

    @Test func connectionFailureRecordsTheTransportError() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let logs = AppServerLogStore(directoryURL: directory.url)
        defer { await #expect(throws: Never.self) { try await logs.close() } }
        let missing = URL(fileURLWithPath: "/tmp/\(UUID()).sock")
        let error = #expect(throws: AppServerConnectionError.self) { try BridgeControlConnection(socket: missing, purpose: .live([.standardInput, .legacyForm, .openAIForm]), logs: logs) }
        let entries = try await logs.page().entries
        let entry = try #require(entries.first { $0.method == "connection/open" })
        #expect(entry.status == .failure && entry.connection == "bridge")
        #expect(entry.detail == error?.localizedDescription)
    }
}
