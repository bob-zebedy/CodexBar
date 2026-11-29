import Foundation
import Testing

struct BridgePermissionsTests {
    @Test func approvalOptionsUseConversationLanguageAndDefaultToEnglish() throws {
        let schema = BridgeTool.respond.definition["inputSchema"]
        #expect(schema["properties"]["locale"]["type"] == "string" && !schema["required"].elements.contains("locale"))
        let network: BridgeJSON = ["network": ["enabled": .bool(true)]]
        let rpc = BridgeRPCRequest(
            id: .integer(1),
            method: .permissions,
            params: ["cwd": "/project", "permissions": network],
            permissions: .init(),
            changedPaths: nil
        )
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
        let project = "/project"
        let fixture = BridgeFixture()
        var permissions = BridgePermissions(sandbox: .workspaceWrite, approvalsReviewer: .autoReview, writableRoots: [extra])
        let options = try permissions.threadOptions(project: project, bridgeDirectory: bridge)
        #expect(options["approvalPolicy"] == "on-request")
        #expect(options["approvalsReviewer"] == "auto_review")
        let config = try #require(options["config"])
        #expect(config["permissions.codexbar-bridge"]["filesystem"][extra] == "write")
        #expect(config["permissions.codexbar-bridge"]["filesystem"][CodexPaths.canonicalPath(bridge.path)] == "none")
        #expect(config["permissions.codexbar-bridge"]["network"]["enabled"] == .bool(false))
        let result = try fixture.call("thread/start", .object(options))
        try permissions.validate(result, project: project)
        var mismatch = permissions
        mismatch.writableRoots = []
        #expect(throws: BridgeFailure.self) { try mismatch.validate(result, project: project) }
        mismatch = permissions
        mismatch.approvalsReviewer = .user
        #expect(throws: BridgeFailure.self) { try mismatch.validate(result, project: project) }

        permissions.sandbox = .fullAccess
        let full = try permissions.threadOptions(project: project, bridgeDirectory: bridge)
        #expect(full["sandbox"] == "danger-full-access" && full["config"] == nil)
        #expect(permissions.effectiveNetwork == .allow)
        try permissions.validate(fixture.call("thread/start", .object(full)), project: project)
        permissions.sandbox = .readOnly
        #expect(permissions.effectiveNetwork == .deny)
        permissions.network = .allow
        let reader = try permissions.threadOptions(project: project, bridgeDirectory: bridge)
        #expect(reader["config"]?["permissions.codexbar-bridge"]["filesystem"][extra] == .null)
        try permissions.validate(fixture.call("thread/start", .object(reader)), project: project)
    }

    @Test func approvalDecisionsRespectConfiguredPermissionsAndKeepQuestionsAvailable() throws {
        let offline = BridgePermissions(sandbox: .workspaceWrite, network: .deny)
        let automatic = BridgePermissions(sandbox: .workspaceWrite, network: .allow, approval: .deny)
        func request(_ method: BridgeRPCRequest.Method, _ permissions: BridgePermissions, _ params: BridgeJSON) -> BridgeRPCRequest {
            BridgeRPCRequest(id: .integer(1), method: method, params: params, permissions: permissions, changedPaths: nil)
        }
        let network: BridgeJSON = ["cwd": "/project", "permissions": ["network": ["enabled": .bool(true)]]]
        let command: BridgeJSON = ["cwd": "/project", "command": "pwd"]
        let accept: BridgeJSON = ["action": "accept", "content": ["decision": "allow_for_turn"]]
        let declined = request(.permissions, automatic, network)
        #expect(declined.form == nil)
        #expect(throws: BridgeFailure.self) { try declined.answer(accept) }
        #expect(try declined.answer(["action": "decline"]) == ["scope": "turn", "permissions": [:]])
        #expect(try request(.permissions, .init(), network).answer(accept) == ["scope": "turn", "permissions": network["permissions"]])
        #expect(request(.command, offline, command).form != nil)
        let destination = request(.command, offline, ["networkApprovalContext": ["host": "example.org:443", "protocol": "https"]])
        #expect(destination.approvalDetails == "https://example.org:443")
        #expect(try destination.answer(["action": "accept", "content": ["decision": "allow_for_session"]]) == ["decision": "acceptForSession"])
        #expect(request(.command, automatic, command).form == nil)
        #expect(request(.fileChange, automatic, ["grantRoot": "/project", "reason": "edit"]).form == nil)
        #expect(request(.userInput, automatic, ["questions": [["id": "file", "question": "Which file?"]]]).form != nil)
    }

    @Test func commandAndFileApprovalsRespectTheirRequestedScope() throws {
        let writer = BridgePermissions(sandbox: .workspaceWrite)
        let allowOnce: BridgeJSON = ["action": "accept", "content": ["decision": "allow_once"]]
        func command(_ extras: BridgeJSON) -> BridgeRPCRequest {
            var params = extras.fields ?? [:]
            params["cwd"] = "/project"
            params["command"] = "pwd"
            return BridgeRPCRequest(id: .integer(1), method: .command, params: .object(params), permissions: writer, changedPaths: nil)
        }
        let outside: BridgeJSON = ["fileSystem": ["write": ["/other"]]]
        let denied = command(["additionalPermissions": outside])
        #expect(denied.form == nil)
        #expect(throws: BridgeFailure.self) { try denied.answer(allowOnce) }
        #expect(command(["additionalPermissions": ["network": ["enabled": .bool(true)]]]).form == nil)
        let noOneTimeApproval = command(["availableDecisions": ["cancel"]])
        #expect(noOneTimeApproval.form == nil)
        #expect(throws: BridgeFailure.self) { try noOneTimeApproval.answer(allowOnce) }
        #expect(try command(["availableDecisions": ["accept", "cancel"]]).answer(allowOnce) == ["decision": "accept"])

        let requested: BridgeJSON = ["fileSystem": ["write": ["/project/output"]]]
        let params: BridgeJSON = ["cwd": "/project", "permissions": requested]
        let file = BridgeRPCRequest(id: .integer(2), method: .permissions, params: params, permissions: writer, changedPaths: nil)
        #expect(try file.answer(["action": "accept", "content": ["decision": "allow_for_turn"]]) == ["permissions": requested, "scope": "turn"])
        let session: BridgeJSON = ["action": "accept", "content": ["decision": "allow_for_session"]]
        #expect(try file.answer(session) == ["permissions": requested, "scope": "session"])
        #expect(try command(["availableDecisions": ["accept", "acceptForSession"]]).answer(session) == ["decision": "acceptForSession"])
        #expect(throws: BridgeFailure.self) { try command([:]).answer(session) }
        #expect(throws: BridgeFailure.self) { try command(["availableDecisions": ["accept"]]).answer(session) }
        let change = BridgeRPCRequest(id: .integer(3), method: .fileChange, params: [:], permissions: .init(), changedPaths: ["/other/output"])
        #expect(try change.answer(session) == ["decision": "acceptForSession"])
        #expect(throws: BridgeFailure.self) { try change.answer(["action": "accept", "content": ["decision": "allow_for_turn"]]) }
    }
}
