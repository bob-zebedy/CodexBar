import Foundation
import Synchronization
import Testing

@Suite(.tags(.integration))
struct BridgeTaskLifecycleTests {
    @Test func writeLockAfterThreadCreationLeavesTheFirstTurnUnsent() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let store = try BridgeStore(directory: directory.url)
        let writer = try Mutex(BridgeSQLite(url: BridgeStore.databaseURL(in: directory.url)))
        let upstream = BridgeFixture { method, _ in
            if method == "thread/start" {
                try writer.withLock { try $0.run("BEGIN IMMEDIATE") }
            }
        }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "client").id
        let args: BridgeJSON = ["workspace": .string(directory.url.path), "prompt": "hello", "operationId": "start"]
        let initial = await #expect(throws: BridgeFailure.self) { try await runtime.execute(.start, args: args, configurationID: owner) }
        try writer.withLock { try $0.run("COMMIT") }
        let task = try #require(initial?.detail)
        #expect(initial?.code == "outcome_unknown" && !task.isEmpty)
        #expect(try store.task(task) == nil)
        #expect(await runtime.routes[task] == nil)
        let retry = await #expect(throws: BridgeFailure.self) { try await runtime.execute(.start, args: args, configurationID: owner) }
        #expect(retry?.code == "outcome_unknown")
        #expect(upstream.starts == 1 && upstream.answer == nil)
        await runtime.shutdown()
    }

    @Test func interruptAfterRestartSendsOnlyTheTargetIDsWhenTheWorkspaceHasMoved() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let workspace = directory.url.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let received = Mutex<[BridgeJSON]>([])
        let upstream = BridgeFixture { method, params in
            if method == "turn/interrupt" {
                received.withLock { $0.append(params) }
            }
        }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "client").id
        let start = try await runtime.execute(.start, args: ["workspace": .string(workspace.path), "prompt": "hello", "operationId": "start"], configurationID: owner)
        await runtime.shutdown()
        try FileManager.default.moveItem(at: workspace, to: directory.url.appendingPathComponent("moved"))

        let reopened = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await reopened.load()
        let result = try await reopened.execute(.interrupt, args: ["taskId": start["taskId"], "turnId": start["turnId"]], configurationID: owner)
        #expect(result["status"] == "interrupt_requested")
        #expect(received.withLock { $0 } == [["threadId": start["taskId"], "turnId": start["turnId"]]])
        await reopened.shutdown()
    }

    @Test(arguments: ["deleted", "unsubscribed", "rejected", "disconnected"])
    func retiringOneConfigurationPreservesOtherRequestsWhileTheSharedConnectionIsOpen(outcome: String) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let upstream = BridgeFixture { method, _ in
            guard method == "thread/unsubscribe" else { return }
            if outcome == "rejected" {
                throw AppServerError.serverError(.init(code: -32000, message: "Thread already closed", data: nil))
            }
            if outcome == "disconnected" {
                throw AppServerError.serverConnectionClosed
            }
        }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { purpose in
            if case let .live(route) = purpose {
                #expect(route == .standardInput)
            }
            return upstream
        }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "retiring").id
        let other = try await runtime.createConfiguration(name: "continuing").id
        func start(_ configuration: UUID, operation: String) async throws -> BridgeJSON {
            let args: BridgeJSON = ["workspace": .string(directory.url.path), "prompt": "hello", "operationId": .string(operation)]
            return try await runtime.execute(.start, args: args, configurationID: configuration)
        }
        let started = try await start(owner, operation: "start")
        let sibling = try await start(owner, operation: "second")
        let continuing = try await start(other, operation: "start")
        let task = try started.required("taskId"), turn = try started.required("turnId")
        try await runtime.receive(Self.question(started, id: 39))
        try await runtime.receive(Self.question(sibling, id: 40))
        try await runtime.receive(Self.question(sibling, id: 41))
        try await runtime.receive(["method": "serverRequest/resolved", "params": ["threadId": sibling["taskId"], "requestId": .integer(41)]])
        upstream.enqueue(Self.question(continuing, id: 42))
        _ = await runtime.pollAndReconcile()
        let page = try await runtime.execute(.wait, args: ["taskId": continuing["taskId"], "timeoutSeconds": .integer(0)], configurationID: other)
        let request = page["nextAction"]["arguments"]
        try #require(request["requestId"].text != nil)
        #expect(upstream.answeredRPCIDs.isEmpty)
        try await runtime.deleteConfiguration(owner)
        #expect(upstream.answeredRPCIDs.compactMap(\.int).sorted() == [39, 40])
        #expect(await runtime.subscriptions[task] == .retiring(turn: turn))
        #expect(await runtime.routes[task] != nil)
        if outcome == "deleted" {
            upstream.enqueue(["method": "thread/deleted", "params": ["threadId": .string(task)]])
        } else {
            upstream.enqueue(["method": "turn/completed", "params": ["threadId": .string(task), "turn": ["id": .string(turn), "status": "completed"]]])
        }
        _ = await runtime.pollAndReconcile()
        #expect(await runtime.subscriptions[task] == nil)
        #expect(await runtime.routes[task] == nil)
        if outcome == "disconnected" {
            let failure = await #expect(throws: BridgeFailure.self) { try await runtime.respond(request, configurationID: other, response: ["action": "decline"]) }
            #expect(failure?.code == "request_closed")
        } else {
            _ = try await runtime.respond(request, configurationID: other, response: ["action": "decline"])
            #expect(upstream.answer == ["id": .integer(42), "result": ["answers": [:]]])
        }
        await runtime.shutdown()
    }

    // MARK: - 重连后的事件回放

    @Test(arguments: [false, true])
    func restoredThreadReplaysLiveEventsInOrderAfterHistoryIsReady(delayed: Bool) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let resumes = Mutex(0)
        let upstream = BridgeFixture { method, _ in
            if method == "thread/resume" {
                resumes.withLock { $0 += 1 }
            }
        }
        let original = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await original.setEnabled(true)
        let owner = try await original.createConfiguration(name: "client", permissions: .init(approval: .deny)).id
        let started = try await original.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "hello", "operationId": "start"], configurationID: owner)
        let turn = try started.required("turnId")
        upstream.setHistory(turn, items: [], running: true)
        await original.shutdown()

        let unavailable = Mutex(delayed)
        let failedReads = Mutex(0)
        let restored = try preferences.makeBridgeRuntime(in: directory.url) { purpose in
            if purpose == .history, unavailable.withLock({ $0 }) {
                failedReads.withLock { $0 += 1 }
                throw AppServerError.serverTimeout
            }
            if case let .live(route) = purpose {
                #expect(route.isEmpty)
            }
            return upstream
        }
        try await restored.load()
        _ = await restored.pollAndReconcile()
        let wait: BridgeJSON = ["taskId": started["taskId"], "turnId": started["turnId"], "timeoutSeconds": .integer(0)]
        let first = try await restored.execute(.wait, args: wait, configurationID: owner)
        let item: BridgeJSON = ["threadId": started["taskId"], "turnId": started["turnId"], "item": ["id": "work", "type": "commandExecution"]]
        upstream.enqueue(["method": "item/started", "params": item])
        upstream.enqueue(Self.question(started, id: 40))
        upstream.enqueue(["method": "serverRequest/resolved", "params": ["threadId": started["taskId"], "requestId": .integer(40)]])
        upstream.enqueue(Self.question(started, id: 41))
        upstream.enqueue(["method": "item/completed", "params": item])
        _ = await restored.pollAndReconcile()
        if delayed {
            let pending = try await restored.execute(.wait, args: wait, configurationID: owner)
            #expect(pending["freshness"] == "reconciling" && pending["pendingRequests"] == [] && pending["retryAfterSeconds"].int == 1)
            #expect(failedReads.withLock { $0 } == 1 && upstream.answer?["id"] != .integer(41))
            unavailable.withLock { $0 = false }
        }
        let complete = try await waitForCondition(timeout: .seconds(4), pollInterval: .milliseconds(10)) {
            _ = await restored.pollAndReconcile()
            return await restored.buffers[turn]?.events.last?["type"] == "item/completed"
        }
        try #require(complete)
        let cursor: BridgeJSON = ["taskId": started["taskId"], "after": first["nextCursor"], "timeoutSeconds": .integer(0)]
        let page = try await restored.execute(.wait, args: cursor, configurationID: owner)
        #expect(resumes.withLock { $0 } == 1)
        #expect(page["freshness"] == "current" && page["pendingRequests"].elements.count == 1)
        #expect(page["events"].elements.map { $0["type"] } == ["item/started", "input_requested", "request_closed", "input_requested", "item/completed"])
        _ = try await restored.respond(page["nextAction"]["arguments"], configurationID: owner, response: ["action": "decline"])
        #expect(upstream.answer == ["id": .integer(41), "result": ["answers": [:]]])
        await restored.shutdown()
    }

    private static func question(_ receipt: BridgeJSON, id: Int) -> BridgeJSON {
        ["id": .integer(id), "method": "item/tool/requestUserInput", "params": [
            "threadId": receipt["taskId"], "turnId": receipt["turnId"], "questions": [["id": "color", "question": "Which color?"]]
        ]]
    }

    @Test(arguments: ["running", "waiting", "unchanged", "revoked", "cleared", "completed"])
    func overflowingRecoveryRetainsCurrentStatusAndUnresolvedRequests(outcome: String) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let flags: BridgeJSON = outcome == "waiting" ? [] : ["waitingOnApproval"]
        let upstream = BridgeFixture(resumedStatus: ["type": "active", "activeFlags": flags])
        let original = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await original.setEnabled(true)
        let owner = try await original.createConfiguration(name: "client", permissions: .init(approval: .deny)).id
        let started = try await original.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "hello", "operationId": "start"], configurationID: owner)
        let task = try started.required("taskId"), turn = try started.required("turnId")
        upstream.setHistory(turn, items: [], running: true)
        await original.shutdown()

        let unavailable = Mutex(true)
        let restored = try preferences.makeBridgeRuntime(in: directory.url) { purpose in
            if purpose == .history, unavailable.withLock({ $0 }) {
                throw AppServerError.serverTimeout
            }
            return upstream
        }
        try await restored.load()
        _ = await restored.pollAndReconcile()
        let wait: BridgeJSON = ["taskId": started["taskId"], "timeoutSeconds": .integer(0)]
        _ = try await restored.execute(.wait, args: wait, configurationID: owner)
        let epoch = try #require(await restored.buffers[turn]?.epoch)
        if outcome != "unchanged" {
            upstream.enqueue(Self.question(started, id: 43))
            upstream.enqueue(Self.question(started, id: 44))
            upstream.enqueue(["method": "serverRequest/resolved", "params": ["threadId": started["taskId"], "requestId": .integer(44)]])
        }
        for _ in 0 ..< 65 {
            upstream.enqueue(["method": "item/started", "params": ["threadId": started["taskId"], "turnId": started["turnId"], "item": ["type": "commandExecution", "id": "work"]]])
        }
        let overflowed = try await waitForCondition(timeout: .seconds(4), pollInterval: .milliseconds(10)) {
            _ = await restored.pollAndReconcile()
            return await restored.buffers[turn]?.epoch != epoch
        }
        try #require(overflowed)
        if outcome == "unchanged" {
            #expect(upstream.answer?["id"].rpcID == nil)
        } else {
            #expect(upstream.answer == ["id": .integer(43), "result": ["answers": [:]]])
        }
        if outcome == "revoked" {
            try await restored.receive(["method": "turn/completed", "params": ["threadId": started["taskId"], "turn": ["id": started["turnId"], "status": "completed"]]])
            try await restored.deleteConfiguration(owner)
            #expect(await restored.subscriptions[task] == nil)
            #expect(upstream.subscriptionsRemoved == [task])
        } else {
            if outcome == "completed" {
                try await restored.receive(["method": "turn/completed", "params": ["threadId": started["taskId"], "turn": ["id": started["turnId"], "status": "completed"]]])
            } else if outcome != "unchanged" {
                let updated: BridgeJSON = outcome == "waiting" ? ["waitingOnUserInput"] : []
                let status: BridgeJSON = outcome == "cleared" ? ["type": "idle"] : ["type": "active", "activeFlags": updated]
                try await restored.receive(["method": "thread/status/changed", "params": ["threadId": started["taskId"], "status": status]])
            }
            unavailable.withLock { $0 = false }
            let recovered = try await waitForCondition(timeout: .seconds(4), pollInterval: .milliseconds(10)) {
                _ = await restored.pollAndReconcile()
                return await restored.subscriptions[task]?.isTrackingTask == true
            }
            try #require(recovered)
            let page = try await restored.execute(.wait, args: wait, configurationID: owner)
            let expected: BridgeJSON = switch outcome {
            case "running", "cleared": "running"
            case "completed": "completed"
            default: "waiting"
            }
            #expect(page["status"] == expected && page["pendingRequests"] == [] && page["freshness"] == "current")
        }
        await restored.shutdown()
    }

    // MARK: - 轮次恢复与线程删除

    @Test func recoveringTheLatestTurnPreservesEarlierEventsAndRevocation() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let unavailable = Mutex(false)
        let upstream = BridgeFixture { method, params in
            if method == "thread/turns/list", params["limit"].int == 1, unavailable.withLock({ $0 }) {
                throw AppServerError.serverTimeout
            }
        }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "client").id
        let first = try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "hello", "operationId": "start"], configurationID: owner)
        let task = try first.required("taskId")
        let answer: BridgeJSON = ["id": "result", "type": "agentMessage", "phase": "final_answer", "text": "First answer"]
        try upstream.setHistory(first.required("turnId"), items: [answer])
        try await runtime.receive(["method": "turn/completed", "params": ["threadId": first["taskId"], "turn": [
            "id": first["turnId"], "status": "completed", "items": [answer]
        ]]])
        let next = try await runtime.execute(.reply, args: ["taskId": first["taskId"], "message": "continue", "operationId": "next"], configurationID: owner)
        let latest = try next.required("turnId")
        upstream.setHistory(latest, items: [], running: true)
        unavailable.withLock { $0 = true }
        let route = await runtime.route(for: task)
        await runtime.disconnect(route)
        let recovering = try await waitForCondition(timeout: .seconds(4), pollInterval: .milliseconds(10)) {
            _ = await runtime.pollAndReconcile()
            return await runtime.deferredTurnRetry(for: task) != nil
        }
        try #require(recovering)
        try await runtime.receive(Self.question(next, id: 44))
        try await runtime.receive(["method": "serverRequest/resolved", "params": ["threadId": next["taskId"], "requestId": .integer(44)]])
        upstream.enqueue(Self.question(next, id: 43))
        _ = await runtime.pollAndReconcile()
        let page = try await runtime.execute(.wait, args: ["taskId": first["taskId"], "after": first["cursor"], "timeoutSeconds": .integer(0)], configurationID: owner)
        #expect(page["turnId"] == first["turnId"] && page["events"].elements.contains { $0["type"] == "completed" })
        #expect(page["result"] == "First answer" && page["freshness"] == "current" && page["hasMore"] == .bool(false))
        try await runtime.deleteConfiguration(owner)
        #expect(upstream.answeredRPCIDs == [.integer(43)])
        #expect(upstream.answer == ["id": .integer(43), "result": ["answers": [:]]])
        #expect(await runtime.subscriptions[task] == .retiring(turn: latest))
        upstream.enqueue(["method": "turn/completed", "params": ["threadId": next["taskId"], "turn": ["id": next["turnId"], "status": "completed"]]])
        _ = await runtime.pollAndReconcile()
        #expect(await runtime.subscriptions[task] == nil)
        await runtime.shutdown()
    }

    @Test(arguments: [false, true])
    func deletedThreadStopsObservationAndKeepsItsHistory(wasCompleted: Bool) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let deleted = Mutex(false)
        let upstream = BridgeFixture { method, _ in
            if deleted.withLock({ $0 }) {
                Issue.record("Deleted thread received upstream request \(method)")
                throw AppServerError.serverError(.init(code: -32602, message: "thread not found", data: nil))
            }
        }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "client").id
        let startArgs: BridgeJSON = ["workspace": .string(directory.url.path), "prompt": "hello", "operationId": "start"]
        let started = try await runtime.execute(.start, args: startArgs, configurationID: owner)
        let task = try started.required("taskId"), turn = try started.required("turnId")
        let question: BridgeJSON = ["type": "agentMessage", "delivery": "async", "id": "question", "questions": [["title": "Continue?"]]]
        try await runtime.receive(["method": "item/completed", "params": ["threadId": .string(task), "turnId": .string(turn), "item": question]])
        let wait: BridgeJSON = ["taskId": .string(task), "timeoutSeconds": .integer(0)]
        let initial = try await runtime.execute(.wait, args: wait, configurationID: owner)
        let form = try #require(initial["nextAction"]["arguments"].fields)
        if wasCompleted {
            let answer: BridgeJSON = ["type": "agentMessage", "id": "answer", "phase": "final_answer", "text": "Done"]
            try await runtime.receive(["method": "turn/completed", "params": ["threadId": .string(task), "turn": ["id": .string(turn), "status": "completed", "items": [answer]]]])
            let route = await runtime.route(for: task)
            await runtime.disconnect(route)
        }
        async let waiting: Void = runtime.waitForTurnUpdate(task: task, turn: turn, seconds: 30)
        try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) { await runtime.waiters.count == 1 })
        deleted.withLock { $0 = true }
        try await runtime.receive(["method": "thread/deleted", "params": ["threadId": .string(task)]])
        #expect(await runtime.waiters.isEmpty)
        try await waiting
        try await runtime.receive(["method": "turn/started", "params": ["threadId": .string(task), "turn": ["id": .string(turn)]]])
        let snapshot = try await runtime.execute(.wait, args: wait, configurationID: owner)
        let expected: BridgeJSON = wasCompleted ? "completed" : "unknown"
        #expect(snapshot["status"] == expected && snapshot["pendingRequests"] == [])
        let explicit = try await runtime.execute(.wait, args: ["taskId": .string(task), "turnId": .string(turn), "timeoutSeconds": .integer(0)], configurationID: owner)
        #expect(explicit["status"] == expected && explicit["result"] == snapshot["result"])
        if wasCompleted {
            #expect(snapshot["result"] == "Done")
        }
        let failure = await #expect(throws: BridgeFailure.self) {
            try await runtime.respond(.object(form), configurationID: owner, response: ["action": "decline"])
        }
        #expect(failure?.code == "request_closed")
        await runtime.shutdown()

        let reopened = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await reopened.load()
        _ = await reopened.pollAndReconcile()
        let list = try await reopened.execute(.list, args: [:], configurationID: owner)
        #expect(list["tasks"].elements.first?["status"] == expected)
        #expect(try await reopened.execute(.start, args: startArgs, configurationID: owner) == started)
        let store = try BridgeStore(directory: directory.url)
        #expect(try store.prune(now: Date().addingTimeInterval(BridgeStore.retention + 1)) == [task])
        await reopened.shutdown()
    }
}
