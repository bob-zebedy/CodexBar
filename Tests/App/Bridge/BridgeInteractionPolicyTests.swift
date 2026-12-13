import Foundation
import os
import Testing

struct BridgeInteractionPolicyTests {
    @Test func interactivePrivacySurvivesRestartAndRecognizesChildrenBeforeTheirParents() throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let path = directory.url.appendingPathComponent("registry")
        let writer = BridgeInteractiveThreadRegistry(directory: path)
        let reader = BridgeLogPrivacy(interactive: BridgeInteractiveThreadRegistry(directory: path))
        func thread(_ id: String, preview: String, source: Any = "appServer") -> [String: Any] {
            ["params": ["thread": ["id": id, "sessionId": id, "source": source, "threadSource": "user", "preview": preview]]]
        }
        try writer.prepare()
        #expect(reader.trackThreadsAndCheckRedaction(thread("private", preview: "")))
        try writer.record("private")
        let restarted = BridgeLogPrivacy(interactive: BridgeInteractiveThreadRegistry(directory: path))
        #expect(restarted.trackThreadsAndCheckRedaction(["params": ["threadId": "private"]]))
        #expect(restarted.trackThreadsAndCheckRedaction(["params": ["thread": ["id": "child", "sessionId": "private", "parentThreadId": "private"]]]))
        #expect(restarted.trackThreadsAndCheckRedaction(["params": ["threadId": "child"]]))
        #expect(!restarted.trackThreadsAndCheckRedaction(thread("normal", preview: "Ordinary conversation")))
        #expect(!restarted.trackThreadsAndCheckRedaction(["result": ["thread": ["id": "normal"]]], method: "thread/read"))
        #expect(!restarted.trackThreadsAndCheckRedaction(["params": ["threadId": "normal"]]))
        let custom = ["custom": "local-client"]
        #expect(!restarted.trackThreadsAndCheckRedaction(thread("custom", preview: "Ordinary conversation", source: custom)))
        #expect(!restarted.trackThreadsAndCheckRedaction(["params": ["threadId": "custom"]]))
        #expect(restarted.trackThreadsAndCheckRedaction(thread("private", preview: "Private conversation", source: custom)))
        #expect(restarted.trackThreadsAndCheckRedaction(thread("new", preview: "", source: custom)))
        #expect(restarted.trackThreadsAndCheckRedaction(["params": ["threadId": "new"]]))
        #expect(!restarted.trackThreadsAndCheckRedaction(thread("new", preview: "First message", source: custom)))
        for (id, source) in [("unknown", "future" as Any), ("unknown-object", ["future": "local-client"]), ("malformed", ["custom": true])] {
            #expect(restarted.trackThreadsAndCheckRedaction(thread(id, preview: "Conversation", source: source)))
            #expect(restarted.trackThreadsAndCheckRedaction(["params": ["threadId": id]]))
        }
        let orphan: [String: Any] = ["id": "orphan", "sessionId": "unknown-root", "threadSource": "user", "source": custom, "preview": "Conversation"]
        #expect(restarted.trackThreadsAndCheckRedaction(["params": ["thread": orphan]]))
        let markers = try FileManager.default.contentsOfDirectory(atPath: path.path)
        #expect(markers.count == 1 && markers.first?.count == 64)
        let marker = try #require(markers.first)
        #expect(try Data(contentsOf: path.appendingPathComponent(marker)).isEmpty)
        #expect(!restarted.trackThreadsAndCheckRedaction(nil, threadID: "normal"))
        try FileManager.default.moveItem(at: path, to: directory.url.appendingPathComponent("old"))
        #expect(restarted.trackThreadsAndCheckRedaction(nil, threadID: "normal"))
        try writer.prepare()
        try writer.record("normal")
        #expect(restarted.trackThreadsAndCheckRedaction(nil, threadID: "normal"))
        #expect(!restarted.trackThreadsAndCheckRedaction(nil, threadID: "custom"))
    }

    @Test(arguments: [false, true])
    func ordinaryDescendantsFollowTheirParentsInEitherOrder(parentFirst: Bool) throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let writer = BridgeInteractiveThreadRegistry(directory: directory.url)
        let reader = BridgeLogPrivacy(interactive: BridgeInteractiveThreadRegistry(directory: directory.url))
        let root: [String: Any] = ["id": "root", "source": "cli", "threadSource": "user", "preview": "Ordinary conversation"]
        let child: [String: Any] = ["id": "child", "parentThreadId": "root", "sessionId": "root"]
        let grandchild: [String: Any] = ["id": "grandchild", "parentThreadId": "child", "sessionId": "root"]
        let changed = ["method": "thread/status/changed", "params": ["threadId": "grandchild"]] as [String: Any]
        for thread in parentFirst ? [root, child, grandchild] : [grandchild, child, root] {
            _ = reader.trackThreadsAndCheckRedaction(["result": ["thread": thread]], method: "thread/read")
            if !parentFirst, thread["id"] as? String != "root" {
                #expect(reader.trackThreadsAndCheckRedaction(changed))
            }
        }
        #expect(!reader.trackThreadsAndCheckRedaction(changed))
        #expect(!reader.trackThreadsAndCheckRedaction(["result": ["thread": ["id": "root"]]], method: "thread/read"))
        #expect(!reader.trackThreadsAndCheckRedaction(changed))
        #expect(!reader.trackThreadsAndCheckRedaction(["result": ["thread": ["id": "fork", "parentThreadId": "root"]]], method: "thread/read"))
        let otherSession = ["id": "fork", "parentThreadId": "root", "sessionId": "unconfirmed"]
        #expect(reader.trackThreadsAndCheckRedaction(["method": "thread/started", "params": ["thread": otherSession]]))
        let cycle = ["id": "cycle", "parentThreadId": "cycle", "sessionId": "root"]
        #expect(reader.trackThreadsAndCheckRedaction(["result": ["thread": cycle]], method: "thread/read"))
        try writer.record("unconfirmed")
        #expect(reader.trackThreadsAndCheckRedaction(nil, threadID: "fork"))
        #expect(!reader.trackThreadsAndCheckRedaction(changed))
        try writer.record("child")
        #expect(reader.trackThreadsAndCheckRedaction(changed))
        #expect(reader.trackThreadsAndCheckRedaction(nil, threadID: "child"))
        let mixed = ["id": "mixed", "parentThreadId": "root", "forkedFromId": "child"]
        #expect(reader.trackThreadsAndCheckRedaction(["result": ["thread": mixed]], method: "thread/read"))
        #expect(!reader.trackThreadsAndCheckRedaction(nil, threadID: "root"))
        try writer.record("root")
        #expect(reader.trackThreadsAndCheckRedaction(nil, threadID: "root"))
    }

    @Test func independentWritersRegisterRootsConcurrentlyInTheSameDirectory() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let path = directory.url.appendingPathComponent("shared")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in ["first", "second", "first"] {
                group.addTask {
                    let registry = BridgeInteractiveThreadRegistry(directory: path)
                    try registry.prepare()
                    try registry.record(id)
                }
            }
            try await group.waitForAll()
        }
        let roots = BridgeInteractiveThreadRegistry(directory: path)
        #expect(roots.contains("first") && roots.contains("second") && !roots.contains("other"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: path.path).count == 2)
    }

    // MARK: - 交互任务的授权与取消

    @Test(.tags(.integration)) func interactiveTaskRequiresBothConsentAndConfigurationAndCanBeRevoked() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let sources = OSAllocatedUnfairLock(initialState: [BridgeJSON]())
        let upstream = BridgeFixture { method, params in
            if method == "thread/start" {
                sources.withLock { $0.append(params["threadSource"]) }
            }
        }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        var policy = BridgePermissions(sandbox: .fullAccess, approval: .deny)
        #expect(try !BridgePermissions.decode(policy.jsonText()).usesInteractiveInput)
        let owner = try await runtime.createConfiguration(name: "person", permissions: policy).id
        let args: BridgeJSON = ["workspace": .string(directory.url.path), "prompt": "Hello", "operationId": "interactive", "interactive": .bool(true)]
        let start = try BridgeTool.start.parse(args)
        let unavailable = await #expect(throws: BridgeFailure.self) {
            try await runtime.execute(start, configurationID: owner, modes: [.form]) { _ in Issue.record("Unexpected confirmation")
                return [:]
            }
        }
        #expect(unavailable?.code == "interactive_input_unavailable")
        policy.allowsInteractiveInput = true
        try await runtime.updateConfiguration(owner, name: "person", permissions: policy)
        let withoutForms = await #expect(throws: BridgeFailure.self) {
            try await runtime.execute(.start, args: args, configurationID: owner, modes: [])
        }
        #expect(withoutForms?.code == "interactive_input_unavailable")
        let declined = await #expect(throws: BridgeFailure.self) {
            try await runtime.execute(start, configurationID: owner, modes: [.form]) { _ in ["action": "cancel"] }
        }
        #expect(declined?.code == "interactive_start_declined" && sources.withLock { $0.isEmpty })
        let regular = try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "Hello", "operationId": "automatic"], configurationID: owner)
        let created = try await runtime.execute(start, configurationID: owner, modes: [.form]) { _ in ["action": "accept", "content": ["decision": "confirm"]] }
        #expect(try await runtime.execute(.start, args: args, configurationID: owner, modes: []) == created)
        #expect(sources.withLock { $0 } == ["codexbar_bridge", "user"])
        let schema: BridgeJSON = ["type": "object", "properties": ["answer": ["type": "string"]]]
        func request(_ receipt: BridgeJSON, id: Int) async throws {
            let params: BridgeJSON = ["threadId": receipt["taskId"], "turnId": receipt["turnId"], "mode": "form", "message": "Name?", "requestedSchema": schema]
            try await runtime.receive(["method": "mcpServer/elicitation/request", "id": .integer(id), "params": params])
        }
        try await request(regular, id: 1)
        #expect(upstream.answer?["result"]["action"] == "decline")
        try await request(created, id: 2)
        let snapshot = try await runtime.execute(.wait, args: ["taskId": created["taskId"], "timeoutSeconds": .integer(0)], configurationID: owner)
        #expect(snapshot["nextAction"]["tool"] == "codex_respond")
        policy.allowsInteractiveInput = nil
        try await runtime.updateConfiguration(owner, name: "person", permissions: policy)
        #expect(upstream.answer?["id"] == .integer(2) && upstream.answer?["result"]["action"] == "decline")
        try await request(created, id: 3)
        #expect(upstream.answer?["id"] == .integer(3) && upstream.answer?["result"]["action"] == "decline")
        await runtime.shutdown()
    }

    nonisolated enum StartDecision: CaseIterable { case accept, decline, cancelFirstCaller }

    @Test(.tags(.integration), arguments: StartDecision.allCases)
    func overlappingInteractiveStartsShareTheFirstConfirmation(decision: StartDecision) async throws {
        try await InteractiveStartFixture.run { fixture in
            let form = StartConfirmation(accepts: decision != .decline)
            defer { form.release.signal() }
            let first = fixture.submit(form)
            try #require(try await form.shown.wait())
            let second = fixture.submit()
            try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) {
                await fixture.runtime.interactiveStarts[fixture.key]?.callerCount == 2
            })

            if decision == .cancelFirstCaller {
                first.task.cancel()
                await #expect(throws: CancellationError.self) { try await first.value() }
            }
            #expect(fixture.backend.starts == 0)
            form.release.signal()
            switch decision {
            case .decline:
                for caller in [first, second] {
                    let failure = await #expect(throws: BridgeFailure.self) { try await caller.value() }
                    #expect(failure?.code == "interactive_start_declined")
                }
                #expect(fixture.backend.starts == 0)
                let retryForm = StartConfirmation()
                retryForm.release.signal()
                let retry = try await fixture.submit(retryForm).value()
                #expect(retry["turnId"].text != nil && retryForm.presentations == 1)
            case .accept, .cancelFirstCaller:
                let receipt = try await second.value()
                #expect(receipt["taskId"].text != nil && receipt["turnId"].text != nil)
                if decision == .accept {
                    #expect(try await first.value() == receipt)
                }
                #expect(try await fixture.submit().value() == receipt)
            }
            #expect(form.presentations == 1 && fixture.backend.starts == 1)
        }
    }

    @Test(.tags(.integration)) func pendingInteractiveStartRejectsConflictingArguments() async throws {
        try await InteractiveStartFixture.run { fixture in
            let form = StartConfirmation()
            defer { form.release.signal() }
            let original = fixture.submit(form)
            try #require(try await form.shown.wait())
            for conflict in [fixture.submit(prompt: "Different prompt"), fixture.submit(interactive: false)] {
                let failure = await #expect(throws: BridgeFailure.self) { try await conflict.value() }
                #expect(failure?.code == "operation_conflict")
            }
            #expect(fixture.backend.starts == 0)
            form.release.signal()
            #expect(try await original.value()["turnId"].text != nil)
            #expect(form.presentations == 1 && fixture.backend.starts == 1)
        }
    }

    @Test(.tags(.integration), arguments: [false, true])
    func expiredConfirmationCannotCreateAThreadOrFinishItsRetry(revokesPermission: Bool) async throws {
        try await InteractiveStartFixture.run { fixture in
            let oldForm = StartConfirmation()
            let newForm = StartConfirmation()
            defer { oldForm.release.signal()
                newForm.release.signal()
            }
            let original = fixture.submit(oldForm)
            try #require(try await oldForm.shown.wait())
            let oldConfirmation = try #require(await fixture.runtime.interactiveStarts[fixture.key]?.task)
            if revokesPermission {
                var revoked = InteractiveStartFixture.permissions
                revoked.allowsInteractiveInput = false
                try await fixture.runtime.updateConfiguration(fixture.key.configurationID, name: "forms", permissions: revoked)
                let failure = await #expect(throws: BridgeFailure.self) { try await original.value() }
                #expect(failure?.code == "policy_mismatch")
                try await fixture.runtime.updateConfiguration(fixture.key.configurationID, name: "forms", permissions: InteractiveStartFixture.permissions)
            } else {
                original.task.cancel()
                await #expect(throws: CancellationError.self) { try await original.value() }
            }

            let retry = fixture.submit(newForm, prompt: "Retry")
            try #require(try await newForm.shown.wait())
            oldForm.release.signal()
            await oldConfirmation.value
            #expect(fixture.backend.starts == 0)
            newForm.release.signal()
            let receipt = try await retry.value()
            #expect(receipt["turnId"].text != nil && fixture.backend.starts == 1)
            #expect(fixture.backend.answer?["params"]["input"].elements.first?["text"] == "Retry")
            #expect(try await fixture.submit(prompt: "Retry").value() == receipt)
        }
    }

    @Test(.tags(.integration)) func cancellingInteractiveStartWhileConnectingLeavesTheOperationAvailable() async throws {
        let connecting = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let blockFirstConnection: @Sendable () throws -> Void = {
            let first = connecting.withLock { started in
                defer { started = true }
                return !started
            }
            if first, release.wait(timeout: .now() + .seconds(5)) != .success {
                throw AppServerError.serverTimeout
            }
        }
        try await InteractiveStartFixture.run(beforeLiveConnection: blockFirstConnection) { fixture in
            defer { release.signal() }
            let form = StartConfirmation()
            form.release.signal()
            let first = fixture.submit(form)
            try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) { connecting.withLock { $0 } })
            first.task.cancel()
            release.signal()
            await #expect(throws: CancellationError.self) { try await first.value() }
            try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) { await fixture.runtime.interactiveStarts.isEmpty })
            #expect(fixture.backend.starts == 0)
            let retry = try await fixture.submit(form).value()
            #expect(retry["taskId"].text != nil && fixture.backend.starts == 1)
        }
    }

    // MARK: - 客户端能力与权限变更

    @Test func urlAndStandardFormsAdvertiseOnlyApplicableExtensions() {
        let all = Set(BridgeElicitationMode.allCases)
        #expect(Set(BridgeFormCapabilities(all, standardInput: true).extensions.keys) == ["openai/form", "openai/elicitation", "openai/standard-form-input"])
        #expect(Set(BridgeFormCapabilities([.url, .openAIForm], standardInput: true).extensions.keys) == ["openai/elicitation"])
        #expect(BridgeFormCapabilities([.form], standardInput: false).isEmpty)
    }

    @Test(.tags(.integration))
    func approvalsAndFollowUpsUseTheConnectionThatStartedEachTask() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let backend = BridgeFixture()
        let basic = Connection(backend)
        let rich = Connection(backend)
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { purpose in
            switch purpose {
            case .live(.standardInput): basic
            case .live([.standardInput, .openAIForm]): rich
            case .history: backend
            default: throw BridgeFailure("unexpected_capabilities")
            }
        }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "mixed", permissions: .init(sandbox: .fullAccess)).id
        func start(_ operation: String, modes: Set<BridgeElicitationMode>) async throws -> BridgeJSON {
            let tool = try BridgeTool.start.parse(["workspace": .string(directory.url.path), "prompt": "Hello", "operationId": .string(operation)])
            return try await runtime.execute(tool, configurationID: owner, modes: modes) { _ in throw BridgeFailure("unexpected_form") }
        }
        let basicTask = try await start("basic", modes: [.form])
        let richTask = try await start("rich", modes: [.form, .openAIForm])
        for (receipt, connection) in [(basicTask, basic), (richTask, rich)] {
            #expect(connection.starts.withLock { $0 } == [receipt["taskId"]])
            let form: BridgeJSON = ["id": .integer(7), "method": "mcpServer/elicitation/request", "params": [
                "threadId": receipt["taskId"], "turnId": receipt["turnId"], "mode": "form", "message": "Name?", "requestedSchema": ["type": "object", "properties": ["x": ["type": "string"]]]
            ]]
            connection.events.withLock { $0.append(form) }
        }
        _ = await runtime.pollAndReconcile()
        for (receipt, connection) in [(richTask, rich), (basicTask, basic)] {
            let state = try await runtime.execute(.wait, args: ["taskId": receipt["taskId"], "timeoutSeconds": .integer(0)], configurationID: owner)
            _ = try await runtime.respond(state["nextAction"]["arguments"], configurationID: owner, response: ["action": "accept", "content": ["x": receipt["taskId"]]])
            #expect(connection.replies.withLock { $0 } == [receipt["taskId"]])
        }
        let reply = try BridgeTool.reply.parse(["taskId": basicTask["taskId"], "message": "Continue", "operationId": "follow-up"])
        let taskID = try basicTask.required("taskId")
        let next = try await runtime.execute(reply, configurationID: owner, modes: [.form]) { _ in throw BridgeFailure("unexpected_form") }
        #expect(next["taskId"] == basicTask["taskId"] && next["turnId"] != basicTask["turnId"])
        #expect(backend.starts == 2)
        #expect(await runtime.subscribedRoute(for: taskID) == .standardInput)
        #expect(backend.subscriptionsRemoved.isEmpty)
        #expect(basic.starts.withLock { $0 } == [basicTask["taskId"], basicTask["taskId"]])
        #expect(rich.starts.withLock { $0 } == [richTask["taskId"]])
        await runtime.shutdown()
        for connection in [basic, rich] {
            #expect(connection.closeCount.withLock { $0 } == 1)
        }
    }

    @Test(.tags(.integration)) func updatedApprovalSettingsApplyToTheNextTurnEvenAfterAResumeFailure() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let resumes = OSAllocatedUnfairLock(initialState: [BridgeJSON]())
        let backend = BridgeFixture { method, params in
            if method == "thread/resume" {
                let count = resumes.withLock { $0.append(params)
                    return $0.count
                }
                if count == 1 {
                    throw AppServerError.serverError(.init(code: -32000, message: "Temporarily busy", data: nil))
                }
            }
        }
        let denied = Connection(backend)
        let allowed = Connection(backend)
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { purpose in
            switch purpose {
            case .live(.openAIForm): denied
            case .live([.standardInput, .openAIForm]): allowed
            case .history: backend
            default: throw BridgeFailure("unexpected_capabilities")
            }
        }
        try await runtime.setEnabled(true)
        var policy = BridgePermissions(sandbox: .fullAccess, approval: .deny)
        let owner = try await runtime.createConfiguration(name: "forms", permissions: policy).id
        let modes: Set<BridgeElicitationMode> = [.form, .openAIForm]
        let started = try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "Hello", "operationId": "start"], configurationID: owner, modes: modes)
        let task = try started.required("taskId")
        policy.approval = .ask
        try await runtime.updateConfiguration(owner, name: "forms", permissions: policy)
        let reply: BridgeJSON = ["taskId": .string(task), "message": "Continue", "operationId": "continue"]
        await #expect(throws: BridgeFailure.self) { try await runtime.execute(.reply, args: reply, configurationID: owner, modes: modes) }
        #expect(await runtime.subscribedRoute(for: task) == nil)
        let next = try await runtime.execute(.reply, args: reply, configurationID: owner, modes: modes)
        #expect(next["taskId"] == .string(task) && next["turnId"] != started["turnId"])
        #expect(allowed.starts.withLock { $0 } == [.string(task)])
        policy.approval = .deny
        try await runtime.updateConfiguration(owner, name: "forms", permissions: policy)
        _ = try await runtime.execute(.reply, args: ["taskId": .string(task), "message": "Continue", "operationId": "again"], configurationID: owner, modes: modes)
        #expect(denied.starts.withLock { $0 } == [.string(task), .string(task)])
        let attempts = resumes.withLock { $0 }
        #expect(attempts.map { $0["approvalPolicy"] } == ["on-request", "on-request", "never"])
        #expect(attempts.allSatisfy { $0["config"] == [:] })
        await runtime.shutdown()
    }
}

// MARK: - 模拟确认与上游连接

private final class StartConfirmation {
    let shown = TestCheckpoint()
    let release = TestCheckpoint()
    private(set) var presentations = 0
    private let accepts: Bool

    init(accepts: Bool = true) {
        self.accepts = accepts
    }

    func present() async -> BridgeJSON {
        presentations += 1
        shown.signal()
        await release.waitIgnoringCancellation()
        return accepts ? ["action": "accept", "content": ["decision": "confirm"]] : ["action": "decline"]
    }
}

private struct InteractiveStartFixture {
    static let permissions = BridgePermissions(sandbox: .fullAccess, approval: .deny, allowsInteractiveInput: true)
    let runtime: BridgeRuntime
    let backend: BridgeFixture
    let workspace: String
    let key: BridgeOperationKey

    static func run(beforeLiveConnection: @escaping @Sendable () throws -> Void = {}, _ test: (Self) async throws -> Void) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let backend = BridgeFixture()
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { purpose in
            if case .live = purpose {
                try beforeLiveConnection()
            }
            return backend
        }
        defer { await runtime.shutdown() }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "forms", permissions: permissions).id
        try await test(Self(runtime: runtime, backend: backend, workspace: directory.url.path, key: .init(configurationID: owner, tool: .start, id: "client/start")))
    }

    struct Call {
        let task: Task<BridgeJSON, Error>
        let finished: TestCheckpoint

        func value() async throws -> BridgeJSON {
            try #require(try await finished.wait())
            return try await task.value
        }
    }

    func submit(_ form: StartConfirmation? = nil, prompt: String = "Original", interactive: Bool = true) -> Call {
        let finished = TestCheckpoint()
        let task = Task {
            defer { finished.signal() }
            let args: BridgeJSON = ["workspace": .string(workspace), "prompt": .string(prompt), "operationId": "start", "interactive": .bool(interactive)]
            return try await runtime.execute(BridgeTool.start.parse(args), configurationID: key.configurationID, modes: [.form]) { _ in
                guard let form else {
                    Issue.record("Unexpected start confirmation")
                    throw BridgeFailure("unexpected_form")
                }
                return await form.present()
            }
        }
        return Call(task: task, finished: finished)
    }
}

private final nonisolated class Connection: BridgeUpstream, @unchecked Sendable {
    let backend: BridgeFixture
    let events = OSAllocatedUnfairLock(initialState: [BridgeJSON]())
    let starts = OSAllocatedUnfairLock(initialState: [BridgeJSON]())
    let replies = OSAllocatedUnfairLock(initialState: [BridgeJSON]())
    let closeCount = OSAllocatedUnfairLock(initialState: 0)

    init(_ backend: BridgeFixture) {
        self.backend = backend
    }

    func call(_ method: String, _ params: [String: BridgeJSON]) throws -> BridgeJSON {
        if method == "turn/start" {
            starts.withLock { $0.append(params["threadId"] ?? .null) }
        }
        return try backend.call(method, params)
    }

    func pollEvent() throws -> BridgeJSON? {
        events.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    }

    func answer(_: BridgeRPCRequest.Method, id: BridgeJSON, result: BridgeJSON) throws {
        #expect(id == .integer(7))
        replies.withLock { $0.append(result["content"]["x"]) }
    }

    func reject(_: String, id _: BridgeJSON) throws {
        throw BridgeFailure("unexpected_request")
    }

    func close(waitForPeer: Bool) {
        #expect(waitForPeer)
        closeCount.withLock { $0 += 1 }
    }

    func closeImmediately() {
        Issue.record("Unexpected immediate close on a healthy live connection")
    }
}
