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
        for (locale, allow, deny) in [
            (nil as String?, "Allow for this turn", "Deny"),
            ("fr-CA", "Allow for this turn", "Deny"),
            ("en-GB", "Allow for this turn", "Deny"),
            ("zh", "允许当前轮次", "拒绝"),
            ("zh-CN", "允许当前轮次", "拒绝"),
            ("zh-Hans", "允许当前轮次", "拒绝"),
            ("zh-Hant-CN", "Allow for this turn", "Deny"),
            ("zh-TW", "Allow for this turn", "Deny"),
            ("zh-HK", "Allow for this turn", "Deny"),
            ("ru", "Allow for this turn", "Deny")
        ] {
            let form = try #require(request.form(approvalOptions: .init(locale: locale)))
            let choices = form["requestedSchema"]["properties"]["decision"]["oneOf"].elements
            #expect(choices.map { $0["title"].text } == [allow, deny == "拒绝" ? "允许当前会话" : "Allow for this session", deny])
            try #require(choices.map { $0["const"].text } == ["allow_for_turn", "allow_for_session", "deny"])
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
        let options = try permissions.threadOptions(workspace: workspace, bridgeDirectory: bridge)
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
        let full = try permissions.threadOptions(workspace: workspace, bridgeDirectory: bridge)
        #expect(full["sandbox"] == "danger-full-access" && full["config"] == nil)
        #expect(permissions.effectiveNetwork == .allow)
        try permissions.validate(fixture.call("thread/start", .object(full)), workspace: workspace)
        permissions.sandbox = .readOnly
        #expect(permissions.effectiveNetwork == .deny)
        permissions.network = .allow
        let reader = try permissions.threadOptions(workspace: workspace, bridgeDirectory: bridge)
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
        let accept: BridgeJSON = ["action": "accept", "content": ["decision": "allow_for_turn"]]
        #expect(request(.permissions, automatic, network) == nil)
        #expect(BridgeRPCRequest.Method.permissions.declinedResult == ["scope": "turn", "permissions": [:]])
        let permissionRequest = try #require(request(.permissions, .init(), network))
        #expect(try permissionRequest.answer(accept) == ["scope": "turn", "permissions": network["permissions"]])
        #expect(request(.command, offline, command) != nil)
        let destination = try #require(request(.command, offline, ["networkApprovalContext": ["host": "example.org:443", "protocol": "https"]]))
        #expect(destination.summary == "https://example.org:443")
        #expect(try destination.answer(["action": "accept", "content": ["decision": "allow_for_session"]]) == ["decision": "acceptForSession"])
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
        #expect(try file.answer(["action": "accept", "content": ["decision": "allow_for_turn"]]) == ["permissions": requested, "scope": "turn"])
        let session: BridgeJSON = ["action": "accept", "content": ["decision": "allow_for_session"]]
        #expect(try file.answer(session) == ["permissions": requested, "scope": "session"])
        let sessionCommand = try #require(command(["availableDecisions": ["accept", "acceptForSession"]]))
        #expect(try sessionCommand.answer(session) == ["decision": "acceptForSession"])
        let defaultCommand = try #require(command([:]))
        #expect(throws: BridgeFailure.self) { try defaultCommand.answer(session) }
        #expect(throws: BridgeFailure.self) { try once.answer(session) }
        let change = try #require(BridgeRPCRequest(id: .integer(3), method: .fileChange, params: [:], permissions: .init(), changedPaths: ["/other/output"]))
        #expect(try change.answer(session) == ["decision": "acceptForSession"])
        #expect(throws: BridgeFailure.self) { try change.answer(["action": "accept", "content": ["decision": "allow_for_turn"]]) }
    }
}
