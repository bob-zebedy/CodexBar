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
            await runtime.disconnect()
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
        _ = await reopened.tick()
        let list = try await reopened.execute(.list, args: [:], configurationID: owner)
        #expect(list["tasks"].elements.first?["status"] == expected)
        #expect(try await reopened.execute(.start, args: startArgs, configurationID: owner) == started)
        let store = try BridgeStore(directory: directory.url)
        #expect(try store.prune(now: Date().addingTimeInterval(BridgeStore.retention + 1)) == [task])
        await reopened.shutdown()
    }
}
