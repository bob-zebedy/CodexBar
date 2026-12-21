import Foundation
import Testing

struct BridgeElicitationTests {
    private let empty: BridgeJSON = ["type": "object", "properties": [:]]
    private let rich: BridgeJSON = ["type": "object", "properties": ["template": ["type": "openai/imagePicker", "items": [["id": "weekly", "title": "Weekly"]]]]]

    private func form(_ meta: BridgeJSON, schema: BridgeJSON, mode: BridgeJSON = "form", server: BridgeJSON = "fixture") -> BridgeJSON {
        ["mode": mode, "serverName": server, "message": "Choose a template", "requestedSchema": schema, "_meta": meta]
    }

    private func rpc(_ params: BridgeJSON, policy: BridgePermissions.Approval = .ask) -> BridgeRPCRequest? {
        BridgeRPCRequest(id: .integer(7), method: .elicitation, params: params, permissions: .init(approval: policy), changedPaths: nil)
    }

    private func pending(_ params: BridgeJSON) throws -> BridgePendingRequest {
        try BridgePendingRequest(id: "request", source: .rpc(#require(rpc(params))), task: "thread", turn: "turn")
    }

    @Test func onlyExplicitlyNonblockingRequestsLeaveTheTurnRunning() throws {
        var params = try #require(form([:], schema: empty).fields)
        for flag: BridgeJSON? in [nil, .null, .bool(true), .bool(false)] {
            params["isBlocking"] = flag
            var queue = BridgePendingRequests()
            let request = try pending(.object(params))
            let inserted = queue.insert(request)
            try #require(inserted)
            #expect(queue.blockingTurns.contains(.init(task: request.task, turn: request.turn)) == (flag != .bool(false)))
        }
    }

    private func url(_ address: BridgeJSON = "https://fixture.example/authorize?state=private", connector: Bool = false) -> BridgeJSON {
        var fields: [String: BridgeJSON] = ["mode": "url", "url": address, "elicitationId": "challenge", "message": "Authorize the app", "serverName": "fixture"]
        if connector {
            fields["serverName"] = "codex_apps"
            fields["_meta"] = ["_codex_apps": ["connector_auth_failure": ["is_auth_failure": .bool(true), "connector_id": "drive"]]]
        }
        return .object(fields)
    }

    private func suggestion(action: BridgeJSON = "install", link: BridgeJSON = .null, server: BridgeJSON = "codex_apps") -> BridgeJSON {
        form([
            "codex_approval_kind": "tool_suggestion",
            "tool_type": "plugin",
            "suggest_type": action,
            "tool_name": "Calendar",
            "tool_id": "calendar",
            "suggest_reason": "See your calendar",
            "install_url": link,
            "persist": "always"
        ], schema: empty, server: server)
    }

    @Test func markedInputUsesOriginalSchemaAndRequiresAHumanForEmptyInput() throws {
        let schema: BridgeJSON = ["type": "object", "properties": ["answer": ["type": "string"]]]
        let marked: BridgeJSON = ["codex_requires_user_input": .bool(true)]
        let input = try #require(rpc(form(marked, schema: schema), policy: .deny))
        #expect(!input.isApproval)
        let presented = try #require(try pending(form(marked, schema: schema)).form())
        #expect(presented["requestedSchema"] == schema && presented["_meta"] == marked)
        #expect(try input.answer(["action": "accept", "content": ["answer": "weekly"]])["content"] == ["answer": "weekly"])
        let acknowledgement = try #require(rpc(form(marked, schema: empty), policy: .deny))
        #expect(throws: BridgeFailure.self) { try acknowledgement.answer(["action": "accept", "content": [:]]) }
        #expect(try acknowledgement.answer(["action": "accept", "content": ["decision": "confirm"]]) == ["action": "accept", "content": [:], "_meta": .null])
        #expect(try acknowledgement.answer(["action": "cancel"]) == ["action": "cancel", "content": .null, "_meta": .null])
        for meta: BridgeJSON in [["codex_requires_user_input": "true"], ["codex_approval_kind": "future"], ["codex_strict_auto_review": .bool(true)], ["codex_sensitive_action": .bool(true)]] {
            #expect(rpc(form(meta, schema: schema)) == nil)
        }
    }

    @Test func confirmationGrantsOnlyTheChosenOfferedScope() throws {
        let params = form(["persist": ["session", "always"]], schema: empty)
        let approval = try #require(rpc(params))
        #expect(approval.isApproval && !BridgeRuntime.ThreadSubscription.unverified.permits(approval))
        #expect(rpc(params, policy: .deny) == nil)
        let choices = try #require(try pending(params).form())["requestedSchema"]["properties"]["decision"]["oneOf"].elements
        #expect(choices.map { $0["const"] } == ["allow_once", "allow_session", "allow_always", "deny"])
        #expect(try approval.answer(["action": "accept", "content": ["decision": "allow_always"]]) == ["action": "accept", "content": .null, "_meta": ["persist": "always"]])
        #expect(try approval.answer(["action": "accept", "content": ["decision": "allow_once"], "_meta": ["persist": "always"]])["_meta"] == .null)
        let sessionOnly = try #require(rpc(form(["persist": "session"], schema: empty)))
        #expect(throws: BridgeFailure.self) { try sessionOnly.answer(["action": "accept", "content": ["decision": "allow_always"]]) }
        #expect(try approval.answer(["action": "cancel"])["_meta"] == .null)
    }

    @Test(arguments: ["zh-CN", "en-US"]) func fieldApprovalKeepsBusinessAnswersSeparateFromPermissionScope(locale: String) throws {
        let schema: BridgeJSON = ["type": "object", "properties": ["confirmed": ["type": "boolean"], "decision": ["type": "string"]], "required": ["confirmed", "decision"]]
        let params = form(["persist": "session", "locale": "zh-CN", "progressToken": .integer(3), "codex_requires_user_input": .bool(true)], schema: schema)
        let rpc = try #require(rpc(params))
        #expect(rpc.isApproval)
        #expect(self.rpc(params, policy: .deny) == nil)
        var request = try pending(params)
        let approvalOptions = BridgeApprovalOptions(locale: locale)
        let scope = try #require(request.presentation(modes: [.form], approvalOptions: approvalOptions))
        #expect(scope.form["message"] == "fixture\nChoose a template")
        let options = scope.form["requestedSchema"]["properties"]["decision"]["oneOf"].elements
        #expect(options.map { $0["const"] } == ["allow_once", "allow_session", "deny"])
        #expect(throws: BridgeFailure.self) { try rpc.reply(to: ["action": "accept", "content": ["decision": "allow_always"]], customText: .null, presentation: scope) }
        #expect(try rpc.reply(to: ["action": "accept", "content": ["decision": "deny"]], customText: .null, presentation: scope) == .submit(BridgeRPCRequest.Method.elicitation.declinedResult))
        let answers: BridgeJSON = ["confirmed": .bool(false), "decision": "deny"]
        let reply: BridgeJSON = ["action": "accept", "content": answers, "_meta": ["locale": "en-US", "persist": "always", "codex_sensitive_action": .bool(true), "com.mcp.tools/secret": "discard"]]
        let choices: [(BridgeJSON, BridgeJSON)] = [("allow_session", ["persist": "session", "locale": "en-US"]), ("allow_once", ["locale": "en-US"])]
        for (decision, expectedMeta) in choices {
            let selection = try rpc.reply(to: ["action": "accept", "content": ["decision": decision]], customText: .null, presentation: scope)
            guard case let .advance(stage) = selection else {
                Issue.record("Expected the business input form")
                return
            }
            request.stage = stage
            let input = try #require(request.presentation(modes: [.form], approvalOptions: approvalOptions))
            #expect(input.form["message"] == params["message"])
            #expect(input.form["requestedSchema"] == schema && input.form["_meta"] == ["locale": "zh-CN", "codex_requires_user_input": .bool(true)])
            #expect(try rpc.reply(to: reply, customText: .null, presentation: input) == .submit(["action": "accept", "content": answers, "_meta": expectedMeta]))
            #expect(try rpc.reply(to: ["action": "cancel"], customText: .null, presentation: input) == .submit(["action": "cancel", "content": .null, "_meta": .null]))
        }
        for meta: BridgeJSON in [["_codex_apps": [:]], ["com.mcp.tools/secret": "reserved"], ["progressToken": [:]]] {
            #expect(self.rpc(form(meta, schema: schema)) == nil)
        }
        var standardURL = try #require(url().fields)
        standardURL["serverName"] = "codex_apps"
        #expect(try pending(.object(standardURL)).canPresent(in: [.url]))
    }

    @Test func authorizationLinksAndInstallationsKeepTheirScopeAndRequireCompletion() throws {
        let plain = try #require(rpc(url()))
        #expect(plain.isApproval && !BridgeRuntime.ThreadSubscription.unverified.permits(plain))
        #expect(try plain.answer(["action": "accept", "content": ["unexpected": "value"], "_meta": ["persist": "always"]]) == ["action": "accept", "content": .null, "_meta": .null])
        for address: BridgeJSON in ["http://fixture.example/a", "file:///tmp/a", "javascript:alert(1)", "https://name:secret@fixture.example/a", "/relative"] {
            #expect(rpc(url(address)) == nil)
            #expect(rpc(suggestion(link: address)) == nil)
        }
        #expect(rpc(url("https://chatgpt.com.fixture.example/a", connector: true)) == nil)
        #expect(rpc(url("https://apps.chatgpt.com/a", connector: true)) != nil)
        #expect(rpc(url(), policy: .deny) == nil)
        #expect(rpc(suggestion(), policy: .deny) == nil)
        #expect(rpc(suggestion(server: "external")) == nil)
        #expect(rpc(suggestion(action: "auth")) == nil)
        let install = try #require(rpc(suggestion(action: "enable")))
        #expect(throws: BridgeFailure.self) { try install.answer(["action": "accept"]) }
        #expect(try install.answer(["action": "accept", "content": ["decision": "never_suggest"]]) == ["action": "decline", "content": .null, "_meta": ["persist": "always"]])
        let linked = try #require(rpc(suggestion(link: "https://fixture.example/install")))
        let request = BridgePendingRequest(id: "request", source: .rpc(linked), task: "thread", turn: "turn")
        let manual = try #require(request.presentation(modes: [.form], approvalOptions: .init()))
        #expect(manual.form["message"].text?.contains("Install Calendar (calendar)") == true)
        #expect(manual.form["message"].text?.contains("https://") == false)
        #expect(try linked.reply(to: ["action": "accept", "content": ["decision": "confirm"]], customText: .null, presentation: manual)
            == .submit(["action": "accept", "content": .null, "_meta": .null]))
    }

    // MARK: - 日志隐私与请求上限

    @Test func protectedLogsKeepRoutingAndDecisions() throws {
        let browser = form(["codex_approval_kind": "browser_auth", "origin": "https://private.example", "browser_auth_challenge_id": "secret"], schema: empty)
        for params in [url(), browser, suggestion(link: "https://private.example/install"), form(["example/demo": "private"], schema: rich, mode: "openaiForm")] {
            let method = BridgeRPCRequest.Method.elicitation.rawValue
            var routing = ["serverName": params["serverName"], "mode": params["mode"]]
            if let kind = params["_meta"]["codex_approval_kind"].text {
                routing["_meta"] = ["codex_approval_kind": .string(kind)]
            }
            let message: BridgeJSON = ["id": .integer(2), "jsonrpc": "2.0", "method": .string(method), "params": params]
            let object = try #require(try JSONSerialization.jsonObject(with: message.data()) as? [String: Any])
            let expected: BridgeJSON = ["id": .integer(2), "jsonrpc": "2.0", "method": .string(method), "params": .object(routing)]
            #expect(try BridgeLogPayload.elicitationRequest(object) == expected.jsonText())
        }
        let malformed: [String: Any] = ["id": true, "params": ["mode": ["secret"], "turnId": "turn", "_meta": ["codex_approval_kind": "private"]]]
        #expect(BridgeLogPayload.elicitationRequest(malformed) == #"{"params":{"turnId":"turn"}}"#)
        #expect(BridgeLogPayload.elicitationRequest(["params": ["secret"]]) == "{}")
        let reply: BridgeJSON = ["id": "q", "result": ["action": "accept", "content": ["template": "private"], "_meta": ["example/private": "secret", "persist": "always"]]]
        #expect(BridgeLogPayload.elicitationResponse(reply) == #"{"id":"q","result":{"_meta":{"persist":"always"},"action":"accept"}}"#)
        #expect(BridgeLogPayload.elicitationResponse(["id": .integer(3), "error": ["code": .integer(-32601), "message": "private"]]) == #"{"error":{"code":-32601},"id":3}"#)
        #expect(BridgeLogPayload.elicitationResponse(["result": ["action": ["secret"]]]) == "{}")
        #expect(BridgeLogPayload.elicitationResponse(["result": ["action": "private"]]) == "{}")
    }

    @Test(.tags(.integration)) func previewSizeAndPendingLimitRecoverAfterResolution() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let upstream = BridgeFixture()
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "preview").id
        let start = try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "operationId": "preview", "prompt": "preview"], configurationID: owner)
        func receive(_ bytes: Int, id: Int) async throws {
            let preview = "data:image/png;base64," + String(repeating: "A", count: bytes)
            let fields = form(["image": .string(preview)], schema: rich, mode: "openaiForm").fields ?? [:]
            let params = fields.merging(["threadId": start["taskId"], "turnId": start["turnId"]]) { _, new in new }
            try await runtime.receive(["method": "mcpServer/elicitation/request", "id": .integer(id), "params": .object(params)])
        }
        func snapshot() async throws -> BridgeJSON {
            try await runtime.execute(.wait, args: ["taskId": start["taskId"], "after": start["cursor"], "timeoutSeconds": .integer(0)], configurationID: owner)
        }
        try await receive(37337, id: 1)
        #expect(try await snapshot()["pendingRequests"].elements.count == 1)
        try await receive(1024 * 1024, id: 2)
        #expect(try await snapshot()["events"].elements.last?["reason"] == "request_too_large")
        let confirmation: BridgeJSON = [
            "threadId": start["taskId"], "turnId": start["turnId"], "serverName": "fixture", "mode": "form",
            "message": .string(String(repeating: "x", count: 33 * 1024)), "requestedSchema": empty, "_meta": ["persist": "session"]
        ]
        try await runtime.receive(["method": "mcpServer/elicitation/request", "id": .integer(13), "params": confirmation])
        #expect(upstream.answer?["id"] == .integer(13) && upstream.answer?["result"]["action"] == "decline")
        #expect(try await snapshot()["events"].elements.last?["reason"] == "request_too_large")
        for id in 3 ... 11 {
            try await receive(1000 * 1024, id: id)
        }
        let full = try await snapshot()
        #expect(full["pendingRequests"].elements.count == 9 && full["events"].elements.last?["reason"] == "request_capacity_reached")
        #expect(try !full.jsonText().contains("base64"))
        try await runtime.receive(["method": "serverRequest/resolved", "params": ["threadId": start["taskId"], "requestId": .integer(3)]])
        try await receive(1000 * 1024, id: 12)
        #expect(try await snapshot()["events"].elements.last?["type"] == "input_requested")
        await runtime.shutdown()
    }

    // MARK: - 客户端协商与交互完成

    @Test(.tags(.integration), arguments: [BridgeElicitationMode.legacyOpenAIForm, .openAIForm, .url])
    func negotiatedClientsReceiveNativeRequestsAndReplies(mode: BridgeElicitationMode) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let upstream = BridgeFixture()
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        let token = try await runtime.createConfigurationToken(name: "peer")
        let owner = try runtime.configurationID(forToken: token)
        let start = try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "fixture", "operationId": "start"], configurationID: owner, modes: [mode])
        let input = mode == .url ? url() : form(["example/request": "template-picker"], schema: rich, mode: .string(mode.rawValue))
        var params = try #require(input.fields)
        params["threadId"] = start["taskId"]
        params["turnId"] = start["turnId"]
        try await runtime.receive(["id": .integer(7), "method": "mcpServer/elicitation/request", "params": .object(params)])
        let wait: BridgeJSON = ["taskId": start["taskId"], "after": start["cursor"], "timeoutSeconds": .integer(0)]
        let output = BridgeFixtureOutput()
        let peer = BridgePeer(runtime: runtime, output: { try await output.write($0) })
        try await peer.accept(BridgeJSON.object(["credential": .string(token)]).data())
        let capabilities: BridgeJSON = switch mode {
        case .legacyOpenAIForm: ["extensions": ["openai/form": [:]]]
        case .openAIForm: ["extensions": ["openai/elicitation": ["form": [:]]]]
        default: ["elicitation": ["url": [:]]]
        }
        let initRequest: BridgeJSON = ["jsonrpc": "2.0", "method": "initialize", "id": .integer(1), "params": ["protocolVersion": "2025-11-25", "capabilities": capabilities]]
        try await peer.accept(initRequest.data())
        let handshake = try await output.wait { $0["id"] == .integer(1) }
        #expect(BridgeElicitationMode.restored(handshake["session"]) == [mode])
        #expect(BridgeElicitationMode.restored(["forms": .bool(true)]) == [.form])
        await peer.close()
        let resumed = BridgePeer(runtime: runtime, output: { try await output.write($0) })
        try await resumed.accept(BridgeJSON.object(["credential": .string(token), "initialized": .bool(true), "session": handshake["session"]]).data())
        let waitCall: BridgeJSON = ["jsonrpc": "2.0", "method": "tools/call", "id": .integer(2), "params": ["name": "codex_wait", "arguments": wait]]
        try await resumed.accept(waitCall.data())
        let snapshot = try await output.wait { $0["id"] == .integer(2) }["result"]["structuredContent"]
        #expect(try !snapshot.jsonText().contains("state=private"))
        let respond: BridgeJSON = ["jsonrpc": "2.0", "method": "tools/call", "id": .integer(3), "params": ["name": "codex_respond", "arguments": snapshot["nextAction"]["arguments"]]]
        try await resumed.accept(respond.data())
        let request = try await output.wait { $0["id"].text?.hasPrefix("form-") == true }
        if mode == .url {
            #expect(request["method"] == "elicitation/create" && request["params"]["mode"] == "url")
            #expect(request["params"]["url"] == params["url"] && request["params"]["elicitationId"] == params["elicitationId"])
        } else {
            #expect(request["method"] == (mode == .legacyOpenAIForm ? "openai/form" : "openai/elicitation/create"))
            #expect(request["params"]["mode"] == (mode == .legacyOpenAIForm ? .null : "form"))
            #expect(request["params"]["requestedSchema"] == rich && request["params"]["_meta"] == ["example/request": "template-picker"])
        }
        let reply: BridgeJSON = ["jsonrpc": "2.0", "id": request["id"], "result": ["action": "accept", "content": ["template": "weekly"], "_meta": ["example/response": "selected", "persist": "always"]]]
        try await resumed.accept(reply.data())
        #expect(try await output.wait { $0["id"] == .integer(3) }["result"]["structuredContent"]["status"] == "submitted")
        #expect(upstream.answer?["result"]["content"] == (mode == .url ? .null : ["template": "weekly"]))
        #expect(upstream.answer?["result"]["_meta"] == (mode == .url ? .null : ["example/response": "selected"]))
        await resumed.close()
        await runtime.shutdown()
    }

    private func interruptFormAfterURL(
        _ runtime: BridgeRuntime,
        respond: BridgeCommand,
        owner: UUID,
        expectedURL: BridgeJSON,
        cancel: Bool
    ) async throws {
        let (accepted, signal) = AsyncStream<Void>.makeStream()
        let operation = Task {
            defer { signal.finish() }
            return try await runtime.execute(respond, configurationID: owner, modes: [.form, .url]) { form in
                guard form["mode"] == "url" else { throw BridgeFailure("client_form_expired") }
                #expect(form["url"] == expectedURL)
                signal.yield(())
                if cancel {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(1))
                    }
                }
                return ["action": "accept"]
            }
        }
        if cancel {
            for await _ in accepted {
                operation.cancel()
                break
            }
            await #expect(throws: CancellationError.self) { try await operation.value }
        } else {
            let expired = await #expect(throws: BridgeFailure.self) { try await operation.value }
            #expect(expired?.code == "client_form_expired")
        }
    }

    private func browserHandoffForm() throws -> BridgeJSON {
        let browser = form([
            "codex_approval_kind": "browser_auth",
            "origin": "https://example.com",
            "browser_auth_challenge_id": "private-challenge",
            "fields": [["type": "password", "label": "Browser password"]]
        ], schema: empty)
        let browserRPC = try #require(rpc(browser))
        let threadID = UUID().uuidString.lowercased()
        let native = BridgePendingRequest(id: "browser", source: .rpc(browserRPC), task: threadID, turn: "turn")
        #expect(native.requiredClient(canInterrupt: true).contains("codex://threads/" + threadID))
        #expect(try !(native.info.jsonText()).contains("private-challenge"))
        return browser
    }

    @Test(.tags(.integration), arguments: [true, false])
    func signInAndInstallWaitForCompletionWhileBrowserRequestsStayWithCodex(connector: Bool) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let upstream = BridgeFixture()
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "user", permissions: .init()).id
        let modes: Set<BridgeElicitationMode> = [.url, .form]
        let start = try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "fixture", "operationId": "start"], configurationID: owner, modes: modes)
        let wait = try BridgeTool.wait.parse(["taskId": start["taskId"], "after": start["cursor"], "timeoutSeconds": .integer(0)])
        func snapshot() async throws -> BridgeJSON {
            try await runtime.execute(wait, configurationID: owner, modes: modes) { _ in throw BridgeFailure("unexpected_form") }
        }
        func receive(_ params: BridgeJSON, id: Int) async throws {
            var fields = try #require(params.fields)
            fields["threadId"] = start["taskId"]
            fields["turnId"] = start["turnId"]
            try await runtime.receive(["method": "mcpServer/elicitation/request", "id": .integer(id), "params": .object(fields)])
        }
        let before = upstream.answer
        let browser = try browserHandoffForm()
        try await receive(browser, id: 8)
        let handoff = try await snapshot()
        #expect(try handoff["nextAction"] == .null && handoff["formRequired"].text?.contains(start.required("taskId")) == true)
        #expect(try !handoff.jsonText().contains("private-challenge") && !handoff.jsonText().contains("password"))
        let browserID = try #require(handoff["pendingRequests"].elements.first)["requestId"]
        let follow = try BridgeTool.wait.parse(["taskId": start["taskId"], "after": handoff["nextCursor"], "timeoutSeconds": .integer(8)])
        let waiting = Task { try await runtime.execute(follow, configurationID: owner, modes: modes) { _ in throw BridgeFailure("unexpected_form") } }
        for _ in 0 ..< 100 where await runtime.waiters.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await runtime.waiters.count == 1)
        let answerBrowser = try BridgeTool.respond.parse(["taskId": start["taskId"], "requestId": browserID])
        let failure = await #expect(throws: BridgeFailure.self) {
            try await runtime.execute(answerBrowser, configurationID: owner, modes: modes) { _ in ["action": "accept"] }
        }
        #expect(failure?.code == "client_form_required" && upstream.answer == before)

        let secureURL: BridgeJSON = "https://chatgpt.com/apps/fixture?state=private"
        let external = connector ? url(secureURL, connector: true) : suggestion(link: secureURL)
        try await receive(external, id: 9)
        #expect(try await waiting.value["events"].elements.contains { $0["type"] == "approval_requested" })
        let snapshotWithURL = try await snapshot()
        let respond = try BridgeTool.respond.parse(snapshotWithURL["nextAction"]["arguments"])
        #expect(snapshotWithURL["nextAction"]["arguments"]["requestId"] != browserID)
        try await interruptFormAfterURL(runtime, respond: respond, owner: owner, expectedURL: secureURL, cancel: connector)
        #expect(upstream.answer == before)
        let result = try await runtime.execute(respond, configurationID: owner, modes: modes) { form in
            #expect(upstream.answer == before)
            #expect(form["mode"] != "url")
            let message = try form.required("message")
            #expect(message.contains(connector ? "Sign in at chatgpt.com" : "Install Calendar (calendar)"))
            #expect(!message.contains("state=private"))
            return ["action": "accept", "content": ["decision": "confirm"]]
        }
        #expect(result["status"] == "submitted")
        #expect(upstream.answer == ["id": .integer(9), "result": ["action": "accept", "content": .null, "_meta": .null]])
        try await receive(external, id: 10)
        let cancel = try await BridgeTool.respond.parse(snapshot()["nextAction"]["arguments"])
        _ = try await runtime.execute(cancel, configurationID: owner, modes: modes) { form in
            #expect(form["mode"] == "url")
            return ["action": "cancel"]
        }
        #expect(upstream.answer == ["id": .integer(10), "result": ["action": "cancel", "content": .null, "_meta": .null]])
        try await runtime.receive(["method": "serverRequest/resolved", "params": ["threadId": start["taskId"], "requestId": .integer(8)]])
        #expect(try await snapshot()["pendingRequests"] == [])
        #expect(upstream.answer?["id"] == .integer(10))
        await runtime.shutdown()
    }
}

extension BridgePendingRequest {
    func form(approvalOptions: BridgeApprovalOptions = .init()) -> BridgeJSON? {
        presentation(modes: [.form], approvalOptions: approvalOptions)?.form
    }
}

extension BridgeRPCRequest {
    func answer(_ response: BridgeJSON, customText: BridgeJSON = .null) throws -> BridgeJSON {
        let request = BridgePendingRequest(id: "request", source: .rpc(self), task: "thread", turn: "turn")
        let form = try #require(request.presentation(modes: Set(BridgeElicitationMode.allCases), approvalOptions: .init()))
        guard case let .submit(result) = try reply(to: response, customText: customText, presentation: form) else {
            throw BridgeFailure("unexpected_follow_up")
        }
        return result
    }
}
