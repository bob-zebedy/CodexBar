import Foundation
import Testing

struct BridgePermissionsTests {
    @Test(.tags(.integration)) func protectedWritableRootsAreRejectedOnCreateAndEdit() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let bridge = directory.url.appendingPathComponent("Bridge")
        let sibling = directory.url.appendingPathComponent("BridgeWorkspaces")
        let child = bridge.appendingPathComponent("nested")
        for url in [child, sibling] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let alias = directory.url.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: child)
        let runtime = try preferences.makeBridgeRuntime(in: bridge) { BridgeFixture() }
        let saved = try await runtime.createConfiguration(name: "valid", permissions: .init(sandbox: .workspaceWrite, writableRoots: [sibling.path]))
        for url in [bridge, child, alias] {
            let invalid = BridgePermissions(sandbox: .workspaceWrite, writableRoots: [url.path])
            let creation = await #expect(throws: BridgeFailure.self) { try await runtime.createConfiguration(name: "invalid", permissions: invalid) }
            let edit = await #expect(throws: BridgeFailure.self) { try await runtime.updateConfiguration(saved.id, name: "invalid", permissions: invalid) }
            #expect(creation?.code == "invalid_configuration" && edit?.code == "invalid_configuration")
        }
        #expect(await runtime.configurations == [saved])
        let upstream = BridgeFixture()
        let reopened = try preferences.makeBridgeRuntime(in: bridge) { upstream }
        try await reopened.setEnabled(true)
        #expect(await reopened.configurations == [saved])
        try FileManager.default.moveItem(at: sibling, to: directory.url.appendingPathComponent("moved"))
        try FileManager.default.createSymbolicLink(at: sibling, withDestinationURL: child)
        let failure = await #expect(throws: BridgeFailure.self) {
            try await reopened.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "check", "operationId": "start"], configurationID: saved.id)
        }
        #expect(failure?.code == "invalid_configuration" && upstream.starts == 0)
    }

    @Test func approvalOptionsUseConversationLanguageAndDefaultToEnglish() throws {
        let schema = BridgeTool.respond.definition["inputSchema"]
        #expect(schema["properties"]["locale"]["type"] == "string" && !schema["required"].elements.contains("locale"))
        let network: BridgeJSON = ["network": ["enabled": .bool(true)]]
        let rpc = try #require(BridgeRPCRequest(
            id: .integer(1),
            method: .permissions,
            params: ["cwd": "/workspace", "permissions": network],
            permissions: .init(),
            changedPaths: nil
        ))
        let request = BridgePendingRequest(id: "r", source: .rpc(rpc), task: "t", turn: "u")
        let expectedMessage = try network.jsonText() + "\n/workspace"
        for (locale, allow, deny) in [
            (nil as String?, "Allow for this turn", "Deny"),
            ("fr-CA", "Allow for this turn", "Deny"),
            ("en-GB", "Allow for this turn", "Deny"),
            ("zh", "本轮内允许", "拒绝"),
            ("zh-CN", "本轮内允许", "拒绝"),
            ("zh-Hans", "本轮内允许", "拒绝"),
            ("zh-Hant-CN", "Allow for this turn", "Deny"),
            ("zh-TW", "Allow for this turn", "Deny"),
            ("zh-HK", "Allow for this turn", "Deny"),
            ("ru", "Allow for this turn", "Deny")
        ] {
            let form = try #require(request.form(approvalOptions: .init(locale: locale)))
            #expect(form["message"].text == expectedMessage)
            let choices = form["requestedSchema"]["properties"]["decision"]["oneOf"].elements
            #expect(choices.map { $0["title"].text } == [allow, deny == "拒绝" ? "本次会话内允许" : "Allow for this session", deny])
            try #require(choices.map { $0["const"].text } == ["allow_turn", "allow_session", "deny"])
            #expect(try rpc.answer(["action": "accept", "content": ["decision": choices[0]["const"]]]) == ["permissions": network, "scope": "turn"])
            #expect(try rpc.answer(["action": "accept", "content": ["decision": choices[2]["const"]]]) == ["permissions": [:], "scope": "turn"])
        }
    }

    @Test func threadOptionsPreserveUserSelectionsAndValidateEffectivePolicy() throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let extra = CodexPaths.canonicalPath(directory.url.path)
        let bridge = directory.url.appendingPathComponent("Bridge")
        let workspace = "/workspace"
        let fixture = BridgeFixture()
        var permissions = BridgePermissions(sandbox: .workspaceWrite, approvalsReviewer: .autoReview, writableRoots: [extra])
        let options = try permissions.threadOptions(workspace: workspace, protectedDirectories: [CodexPaths.canonicalPath(bridge.path)])
        let shared = CodexPaths.canonicalPath(directory.url.appendingPathComponent("Shared/InteractiveThreads").path)
        let protected = [CodexPaths.canonicalPath(bridge.path), shared]
        let both = try permissions.threadOptions(workspace: workspace, protectedDirectories: protected)
        #expect(both["config"]?["permissions.codexbar-bridge"]["filesystem"][shared] == "none")
        let nested = shared + "/child"
        let restricted = try permissions.threadOptions(workspace: nested, protectedDirectories: protected)
        #expect(restricted["config"]?["permissions.codexbar-bridge"]["filesystem"][nested] == "none")
        #expect(options["approvalPolicy"] == "on-request")
        #expect(options["approvalsReviewer"] == "auto_review")
        let config = try #require(options["config"])
        #expect(config["permissions.codexbar-bridge"]["filesystem"][extra] == "write")
        #expect(config["permissions.codexbar-bridge"]["filesystem"][CodexPaths.canonicalPath(bridge.path)] == "none")
        #expect(config["permissions.codexbar-bridge"]["network"]["enabled"] == .bool(false))
        let result = try fixture.call("thread/start", .object(options))
        try permissions.validate(result, workspace: workspace)
        var mismatch = permissions
        mismatch.writableRoots = []
        #expect(throws: BridgeFailure.self) { try mismatch.validate(result, workspace: workspace) }
        mismatch = permissions
        mismatch.approvalsReviewer = .user
        #expect(throws: BridgeFailure.self) { try mismatch.validate(result, workspace: workspace) }

        permissions.sandbox = .fullAccess
        let full = try permissions.threadOptions(workspace: workspace, protectedDirectories: [CodexPaths.canonicalPath(bridge.path)])
        #expect(full["sandbox"] == "danger-full-access" && full["config"] == nil)
        #expect(permissions.effectiveNetwork == .allow)
        try permissions.validate(fixture.call("thread/start", .object(full)), workspace: workspace)
        permissions.sandbox = .readOnly
        #expect(permissions.effectiveNetwork == .deny)
        permissions.network = .allow
        let reader = try permissions.threadOptions(workspace: workspace, protectedDirectories: [CodexPaths.canonicalPath(bridge.path)])
        #expect(reader["config"]?["permissions.codexbar-bridge"]["filesystem"][extra] == .null)
        try permissions.validate(fixture.call("thread/start", .object(reader)), workspace: workspace)
    }

    @Test(.tags(.integration)) func reorderingWritableRootsKeepsActiveTurnAndPendingApprovals() async throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let fixture = BridgeFixture()
        let bridge = directory.url.appendingPathComponent("Bridge")
        let runtime = try preferences.makeBridgeRuntime(in: bridge) { fixture }
        let paths = try ["a", "b"].map { component in
            let url = directory.url.appendingPathComponent(component)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return CodexPaths.canonicalPath(url.path)
        }
        let original = BridgePermissions(sandbox: .workspaceWrite, writableRoots: paths)
        var reordered = original
        reordered.writableRoots.reverse()
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "writer", permissions: original).id
        let first = try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "first", "operationId": "start"], configurationID: owner)
        let task = first["taskId"]
        let turn = first["turnId"]
        try await runtime.receive(["method": "item/commandExecution/requestApproval", "id": .integer(11), "params": [
            "threadId": task, "turnId": turn, "command": "pwd", "cwd": .string(directory.url.path)
        ]])
        try await runtime.updateConfiguration(owner, name: "writer", permissions: reordered)
        #expect(await runtime.configurations.first?.permissions == reordered)
        let wait = try await runtime.execute(.wait, args: ["taskId": task, "turnId": turn, "timeoutSeconds": .integer(0)], configurationID: owner)
        try #require(wait["pendingRequests"].elements.count == 1)
        let response: BridgeJSON = ["action": "accept", "content": ["decision": "allow_once"]]
        _ = try await runtime.respond(wait["nextAction"]["arguments"], configurationID: owner, response: response)
        #expect(fixture.answer?["result"] == ["decision": "accept"])
        let next = try await runtime.execute(.reply, args: ["taskId": task, "turnId": turn, "message": "continue", "operationId": "next"], configurationID: owner)
        #expect(next["turnId"] == turn)
    }

    @Test func comparesOnlyPermissionsAppliedToTheThread() {
        for sandbox in [BridgePermissions.Sandbox.readOnly, .fullAccess] {
            let original = BridgePermissions(sandbox: sandbox)
            var updated = original
            updated.writableRoots = ["/other"]
            #expect(original.hasSamePolicy(as: updated))
            updated.network = .allow
            #expect(original.hasSamePolicy(as: updated) == (sandbox == .fullAccess))
            updated.approval = .deny
            #expect(!original.hasSamePolicy(as: updated))
        }
        let original = BridgePermissions(sandbox: .workspaceWrite, writableRoots: ["/a"])
        var updated = original
        updated.writableRoots = ["/b"]
        #expect(!original.hasSamePolicy(as: updated))
    }

    @Test func approvalDecisionsRespectConfiguredPermissionsAndKeepQuestionsAvailable() throws {
        let offline = BridgePermissions(sandbox: .workspaceWrite, network: .deny)
        let automatic = BridgePermissions(sandbox: .workspaceWrite, network: .allow, approval: .deny)
        func request(_ method: BridgeRPCRequest.Method, _ permissions: BridgePermissions, _ params: BridgeJSON) -> BridgeRPCRequest? {
            BridgeRPCRequest(id: .integer(1), method: method, params: params, permissions: permissions, changedPaths: nil)
        }
        let network: BridgeJSON = ["cwd": "/workspace", "permissions": ["network": ["enabled": .bool(true)]]]
        let command: BridgeJSON = ["cwd": "/workspace", "command": "pwd"]
        let accept: BridgeJSON = ["action": "accept", "content": ["decision": "allow_turn"]]
        #expect(request(.permissions, automatic, network) == nil)
        #expect(BridgeRPCRequest.Method.permissions.declinedResult == ["scope": "turn", "permissions": [:]])
        let permissionRequest = try #require(request(.permissions, .init(), network))
        #expect(try permissionRequest.answer(accept) == ["scope": "turn", "permissions": network["permissions"]])
        #expect(request(.command, offline, command) != nil)
        let destination = try #require(request(.command, offline, ["networkApprovalContext": ["host": "example.org:443", "protocol": "https"]]))
        #expect(destination.summary == "https://example.org:443")
        #expect(try destination.answer(["action": "accept", "content": ["decision": "allow_session"]]) == ["decision": "acceptForSession"])
        #expect(request(.command, automatic, command) == nil)
        #expect(request(.fileChange, automatic, ["grantRoot": "/workspace", "reason": "edit"]) == nil)
        #expect(request(.userInput, automatic, ["questions": [["id": "file", "question": "Which file?"]]]) != nil)
    }

    @Test func commandAndFileApprovalsRespectTheirRequestedScope() throws {
        let writer = BridgePermissions(sandbox: .workspaceWrite)
        let allowOnce: BridgeJSON = ["action": "accept", "content": ["decision": "allow_once"]]
        func command(_ extras: BridgeJSON) -> BridgeRPCRequest? {
            var params = extras.fields ?? [:]
            params["cwd"] = "/workspace"
            params["command"] = "pwd"
            return BridgeRPCRequest(id: .integer(1), method: .command, params: .object(params), permissions: writer, changedPaths: nil)
        }
        let outside: BridgeJSON = ["fileSystem": ["write": ["/other"]]]
        #expect(command(["additionalPermissions": outside]) == nil)
        #expect(command(["additionalPermissions": ["network": ["enabled": .bool(true)]]]) == nil)
        #expect(command(["availableDecisions": ["cancel"]]) == nil)
        let once = try #require(command(["availableDecisions": ["accept", "cancel"]]))
        #expect(try once.answer(allowOnce) == ["decision": "accept"])

        let requested: BridgeJSON = ["fileSystem": ["write": ["/workspace/output"]]]
        let params: BridgeJSON = ["cwd": "/workspace", "permissions": requested]
        let file = try #require(BridgeRPCRequest(id: .integer(2), method: .permissions, params: params, permissions: writer, changedPaths: nil))
        #expect(try file.answer(["action": "accept", "content": ["decision": "allow_turn"]]) == ["permissions": requested, "scope": "turn"])
        let session: BridgeJSON = ["action": "accept", "content": ["decision": "allow_session"]]
        #expect(try file.answer(session) == ["permissions": requested, "scope": "session"])
        let sessionCommand = try #require(command(["availableDecisions": ["accept", "acceptForSession"]]))
        #expect(try sessionCommand.answer(session) == ["decision": "acceptForSession"])
        let defaultCommand = try #require(command([:]))
        #expect(throws: BridgeFailure.self) { try defaultCommand.answer(session) }
        #expect(throws: BridgeFailure.self) { try once.answer(session) }
        let change = try #require(BridgeRPCRequest(id: .integer(3), method: .fileChange, params: [:], permissions: .init(), changedPaths: ["/other/output"]))
        #expect(try change.answer(session) == ["decision": "acceptForSession"])
        #expect(throws: BridgeFailure.self) { try change.answer(["action": "accept", "content": ["decision": "allow_turn"]]) }
    }

    @Test func mcpElicitationSeparatesInputFromToolAuthorization() throws {
        let empty: BridgeJSON = ["type": "object", "properties": [:]]
        let input: BridgeJSON = ["type": "object", "properties": ["name": ["type": "string"]]]
        func request(_ meta: BridgeJSON, schema: BridgeJSON, policy: BridgePermissions.Approval = .ask) -> BridgeRPCRequest? {
            let params: BridgeJSON = ["mode": "form", "serverName": "fixture", "message": "Review", "requestedSchema": schema, "_meta": meta]
            return BridgeRPCRequest(id: .integer(0), method: .elicitation, params: params, permissions: .init(approval: policy), changedPaths: nil)
        }
        for meta in [BridgeJSON.null, [:]] {
            let ordinary = try #require(request(meta, schema: input, policy: .deny))
            #expect(BridgeRuntime.ThreadSubscription.unverified.permits(ordinary))
            #expect(try ordinary.answer(["action": "accept", "content": ["name": "Ada"]]) == ["action": "accept", "content": ["name": "Ada"], "_meta": .null])
        }
        let tool: BridgeJSON = ["codex_approval_kind": "mcp_tool_call", "tool_name": "inspect", "tool_params": ["target": "Example"]]
        #expect(request(tool, schema: empty, policy: .deny) == nil)
        #expect(request(tool, schema: input) == nil)
        #expect(request(tool, schema: ["type": "object", "properties": [:], "required": ["name"]]) == nil)
        #expect(request(["codex_approval_kind": "other", "tool_name": "inspect"], schema: empty) == nil)
        #expect(request(["codex_approval_kind": "mcp_tool_call"], schema: empty) == nil)
        #expect(request(["codex_approval_kind": "mcp_tool_call", "tool_name": "inspect", "tool_params_display": [["name": "target"]]], schema: empty) == nil)
        let permanentOnly = try #require(request(["codex_approval_kind": "mcp_tool_call", "tool_name": "inspect", "persist": ["always"]], schema: empty))
        #expect(throws: BridgeFailure.self) { try permanentOnly.answer(["action": "accept", "content": ["decision": "allow_session"]]) }
        for persist in [BridgeJSON.string("session"), ["session", "always"]] {
            let meta: BridgeJSON = ["codex_approval_kind": "mcp_tool_call", "tool_name": "inspect", "persist": persist]
            let approval = try #require(request(meta, schema: empty))
            let form = try #require(BridgePendingRequest(id: "r", source: .rpc(approval), task: "t", turn: "u").form())
            #expect(form["requestedSchema"]["properties"]["decision"]["oneOf"].elements.map { $0["const"] } == ["allow_once", "allow_session", "deny"])
            #expect(try approval.answer(["action": "accept", "content": ["decision": "allow_session"]]) == ["action": "accept", "content": .null, "_meta": ["persist": "session"]])
        }
        let once = try #require(request(tool, schema: empty))
        #expect(!BridgeRuntime.ThreadSubscription.unverified.permits(once))
        #expect(!BridgeRuntime.ThreadSubscription.verified(.init(sandbox: .fullAccess)).permits(once))
        let presentation = try #require(BridgePendingRequest(id: "r", source: .rpc(once), task: "t", turn: "u").form())
        #expect(presentation["message"].text?.contains(#"{"target":"Example"}"#) == true)
        #expect(presentation["requestedSchema"]["properties"]["decision"]["oneOf"].elements.map { $0["const"] } == ["allow_once", "deny"])
        #expect(try once.answer(["action": "accept", "content": ["decision": "allow_once"], "_meta": ["persist": "always"]]) == ["action": "accept", "content": .null, "_meta": .null])
        #expect(throws: BridgeFailure.self) { try once.answer(["action": "accept", "content": ["decision": "allow_session"]]) }
        #expect(try once.answer(["action": "accept", "content": ["decision": "deny"]]) == BridgeRPCRequest.Method.elicitation.declinedResult)
        #expect(try once.answer(["action": "cancel"]) == ["action": "cancel", "content": .null, "_meta": ["codex_approval_cancellation_reason": "user"]])
    }

    @Test(.tags(.integration))
    func computerUseToolApprovalRequiresConfirmationAndClosesOnRevocation() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let upstream = BridgeFixture()
        let runtime = try preferences.makeBridgeRuntime(in: directory.url, connect: { upstream })
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "computer", permissions: .init(sandbox: .fullAccess, approvalsReviewer: .autoReview)).id
        let start = try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "fixture", "operationId": "start"], configurationID: owner)
        let params: BridgeJSON = [
            "threadId": start["taskId"], "turnId": start["turnId"], "mode": "form", "serverName": "cua_repl", "message": "Read application state?",
            "requestedSchema": ["type": "object", "properties": [:]], "_meta": [
                "codex_approval_kind": "mcp_tool_call", "tool_name": "get_app_state", "persist": ["session", "always"],
                "tool_params_display": [["name": "app", "display_name": "Application", "value": "Fixture"]]
            ]
        ]
        let beforeRequest = upstream.answer
        try await runtime.receive(["method": "mcpServer/elicitation/request", "id": .integer(0), "params": params])
        let wait: BridgeJSON = ["taskId": start["taskId"], "after": start["cursor"], "timeoutSeconds": .integer(0)]
        let pending = try await runtime.execute(.wait, args: wait, configurationID: owner)
        let approval = try #require(pending["pendingRequests"].elements.first)
        #expect(approval["kind"] == "approval" && approval["summary"] == "cua_repl.get_app_state")
        #expect(pending["events"].elements.contains(["type": "approval_requested", "requestId": approval["requestId"]]))
        #expect(upstream.answer == beforeRequest)
        let action = try BridgeTool.respond.parse(pending["nextAction"]["arguments"])
        _ = try await runtime.execute(action, configurationID: owner, modes: [.form]) { form in
            #expect(form["message"] == "cua_repl.get_app_state\nRead application state?\nApplication: \"Fixture\"")
            let choices = form["requestedSchema"]["properties"]["decision"]["oneOf"].elements.map { $0["const"] }
            #expect(choices == ["allow_once", "allow_session", "deny"])
            return ["action": "accept", "content": ["decision": "allow_session"]]
        }
        #expect(upstream.answer == ["id": .integer(0), "result": ["action": "accept", "content": .null, "_meta": ["persist": "session"]]])

        try await runtime.receive(["method": "mcpServer/elicitation/request", "id": .integer(1), "params": params])
        try await runtime.updateConfiguration(owner, name: "computer", permissions: .init(approval: .deny))
        #expect(upstream.answer == ["id": .integer(1), "result": BridgeRPCRequest.Method.elicitation.declinedResult])
        #expect(try await runtime.execute(.wait, args: wait, configurationID: owner)["pendingRequests"] == [])
        await runtime.shutdown()
    }
}
