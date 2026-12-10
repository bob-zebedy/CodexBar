import Darwin
import Foundation
import os
import Testing

@Suite(.tags(.integration))
struct BridgeRecoveryTests {
    private func withTask(
        upstream: BridgeFixture = BridgeFixture(),
        _ check: (BridgeRuntime, UUID, BridgeJSON, URL, TestPreferences) async throws -> Void
    ) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "client", permissions: .init(sandbox: .workspaceWrite)).id
        let start = try await runtime.execute(.start, args: ["workspace": .string(directory.url.path), "prompt": "check", "operationId": "start"], configurationID: owner)
        try await check(runtime, owner, start, directory.url, preferences)
        await runtime.shutdown()
    }

    private func question(_ id: String, titles: [String] = ["Continue?"]) -> BridgeJSON {
        ["type": "agentMessage", "delivery": "async", "id": .string(id), "questions": .array(titles.map { ["title": .string($0)] })]
    }

    private func emit(_ item: BridgeJSON, to runtime: BridgeRuntime, start: BridgeJSON) async throws {
        try await runtime.receive(["method": "item/completed", "params": ["threadId": start["taskId"], "turnId": start["turnId"], "item": item]])
    }

    private func reply(item: String, index: Int) throws -> BridgeJSON {
        let key: BridgeJSON = ["request_user_input_async", .string(item), .integer(index)]
        let entries: BridgeJSON = try [["questionItemId": .string(key.jsonText()), "answer": "yes"]]
        let text = try "<send_user_message_question_reply>\n" + entries.jsonText() + "\n</send_user_message_question_reply>"
        return ["type": "userMessage", "id": "reply", "content": [["type": "text", "text": .string(text)]]]
    }

    // MARK: - 丢失回执与跨轮次恢复

    @Test(arguments: [false, true]) func anUncommittedFormReceiptPreventsResubmissionAcrossRestart(afterCompletion: Bool) async throws {
        let sends = OSAllocatedUnfairLock(initialState: 0)
        let upstream = BridgeFixture { method, _ in
            if method == "turn/steer" || method == "turn/start" {
                sends.withLock { $0 += 1 }
            }
        }
        try await withTask(upstream: upstream) { runtime, owner, start, directory, preferences in
            let item = question("question")
            let sibling = question("sibling", titles: ["Second form?"])
            try await emit(item, to: runtime, start: start)
            if afterCompletion {
                try await emit(sibling, to: runtime, start: start)
                try await runtime.receive(["method": "turn/completed", "params": ["threadId": start["taskId"], "turn": ["id": start["turnId"], "status": "completed"]]])
            }
            let wait: BridgeJSON = ["taskId": start["taskId"], "timeoutSeconds": .integer(0)]
            let first = try await runtime.execute(.wait, args: wait, configurationID: owner)
            let chosen = try #require(first["pendingRequests"].elements.first { $0["summary"] == "Continue?" })
            let args: BridgeJSON = ["taskId": start["taskId"], "requestId": chosen["requestId"]]
            let answer: BridgeJSON = ["action": "accept", "content": ["q1": "yes"]]
            let db = try BridgeSQLite(url: BridgeStore.databaseURL(in: directory))
            try db.run("""
            CREATE TRIGGER fail_form_receipt BEFORE UPDATE OF status ON operations WHEN NEW.id GLOB 'question/*'
            BEGIN SELECT RAISE(ABORT, 'fixture'); END
            """)
            let failure = await #expect(throws: BridgeFailure.self) { try await runtime.respond(args, configurationID: owner, response: answer) }
            #expect(failure?.code == "outcome_unknown")
            try db.run("DROP TRIGGER fail_form_receipt")
            await runtime.shutdown()
            let turn = try start.required("turnId")
            upstream.setHistory(turn, items: afterCompletion ? [item, sibling] : [item])
            let restored = try preferences.makeBridgeRuntime(in: directory) { upstream }
            try await restored.load()
            let pending = try await restored.execute(.wait, args: ["taskId": start["taskId"], "turnId": .string(turn), "timeoutSeconds": .integer(0)], configurationID: owner)
            let request = try #require(pending["pendingRequests"].elements.first { $0["summary"] == "Continue?" })
            #expect(request["status"] == "outcome_unknown")
            #expect(pending["nextAction"]["arguments"]["requestId"] != request["requestId"])
            let retry = await #expect(throws: BridgeFailure.self) {
                try await restored.respond(["taskId": start["taskId"], "requestId": request["requestId"]], configurationID: owner, response: answer)
            }
            #expect(retry?.code == "outcome_unknown")
            #expect(sends.withLock { $0 } == 2)
            let delivered = try reply(item: "question", index: 0)
            if afterCompletion {
                let latest = try upstream.call("thread/turns/list", ["threadId": start["taskId"]])
                let successor = try #require(latest["data"].elements.first?["id"].text)
                try #require(successor != turn)
                let sent = try #require(upstream.answer?["params"]["input"].elements.first?["text"])
                upstream.setHistory(successor, items: [["type": "userMessage", "id": "delivered", "content": [["type": "text", "text": sent]]]])
            } else {
                try await emit(delivered, to: restored, start: start)
            }
            let reconciled = try await restored.execute(.wait, args: wait, configurationID: owner)
            if afterCompletion {
                #expect(reconciled["turnId"] != start["turnId"])
                #expect(reconciled["pendingRequests"].elements.map { $0["summary"] } == ["Second form?"])
                let receipt = try await restored.respond(reconciled["nextAction"]["arguments"], configurationID: owner, response: answer)
                #expect(receipt["status"] == "submitted")
            } else {
                #expect(reconciled["pendingRequests"] == [])
            }
            await restored.shutdown()
        }
    }

    @Test(arguments: [false, true]) func uncertainFormReconcilesItsImmediateSuccessorBeforeFollowingTheLatestTurn(delivered: Bool) async throws {
        let upstream = BridgeFixture(lostTurnResponseNumber: delivered ? 2 : nil) { method, params in
            if !delivered, method == "turn/start", params["input"].elements.first?["text"].text?.contains("<send_user_message_question_reply>") == true {
                throw AppServerError.serverConnectionClosed
            }
        }
        try await withTask(upstream: upstream) { runtime, owner, start, directory, preferences in
            let task = start["taskId"], first = try start.required("turnId")
            let form = question("form")
            upstream.setHistory(first, items: [form])
            try await emit(form, to: runtime, start: start)
            try await runtime.receive(["method": "turn/completed", "params": ["threadId": task, "turn": ["id": .string(first), "status": "completed"]]])
            let wait: BridgeJSON = ["taskId": task, "timeoutSeconds": .integer(0)]
            let request = try await runtime.execute(.wait, args: wait, configurationID: owner)["nextAction"]["arguments"]
            let lost = await #expect(throws: BridgeFailure.self) {
                try await runtime.respond(request, configurationID: owner, response: ["action": "accept", "content": ["q1": "yes"]])
            }
            try #require(lost?.code == "outcome_unknown")
            await runtime.shutdown()
            var items: [BridgeJSON] = [["type": "agentMessage", "phase": "final_answer", "text": "Second"]]
            if delivered {
                let input = try #require(upstream.answer?["params"]["input"].elements.first)
                items.insert(["type": "userMessage", "id": "delivered", "content": [input]], at: 0)
            } else {
                _ = try upstream.call("turn/start", ["threadId": task])
            }
            let turns = try upstream.call("thread/turns/list", ["threadId": task])
            let second = try #require(turns["data"].elements.first?["id"].text)
            let restored = try preferences.makeBridgeRuntime(in: directory) { upstream }
            try await restored.load()
            upstream.setHistory(second, items: [], running: true)
            let running = try await restored.execute(.wait, args: wait, configurationID: owner)
            #expect(running["turnId"] == .string(second) && running["status"] == "running")
            let uncertain = try await restored.execute(.wait, args: ["taskId": task, "turnId": .string(first)], configurationID: owner)
            #expect(uncertain["pendingRequests"].elements.first?["status"] == "outcome_unknown")
            upstream.setHistory(second, items: items)
            let third = try upstream.call("turn/start", ["threadId": task])["turn"].required("id")
            upstream.setHistory(third, items: [["type": "agentMessage", "phase": "final_answer", "text": "Third"]])
            let latest = try await restored.execute(.wait, args: wait, configurationID: owner)
            #expect(latest["turnId"] == .string(third) && latest["result"] == "Third" && latest["pendingRequests"].elements.isEmpty)
            let db = try BridgeSQLite(url: BridgeStore.databaseURL(in: directory))
            let predicate = delivered ? "status = 'succeeded'" : "status = 'failed' AND error = 'outcome_unknown'"
            #expect(try db.number("SELECT count(*) FROM operations WHERE id GLOB 'question/*' AND \(predicate)") == 1)
            #expect(try await restored.execute(.wait, args: ["taskId": task, "after": start["cursor"]], configurationID: owner)["turnId"] == .string(first))
            let follow = try await restored.execute(.reply, args: ["taskId": task, "message": "Continue", "operationId": "continue"], configurationID: owner)
            #expect(follow["turnId"] != .string(third))
            await restored.shutdown()
        }
    }

    @Test func taskOnlyWaitChecksForExternalTurnsAfterRestartWhileTheOriginalCursorStaysPinned() async throws {
        let upstream = BridgeFixture()
        try await withTask(upstream: upstream) { runtime, owner, start, directory, preferences in
            let task = start["taskId"], first = try start.required("turnId")
            upstream.setHistory(first, items: [["type": "agentMessage", "phase": "final_answer", "text": "First"]])
            try await runtime.receive(["method": "turn/completed", "params": ["threadId": task, "turn": ["id": .string(first), "status": "completed"]]])
            await runtime.shutdown()
            let second = try upstream.call("turn/start", ["threadId": task])["turn"].required("id")
            upstream.setHistory(second, items: [["type": "agentMessage", "phase": "final_answer", "text": "Second"]])
            let restored = try preferences.makeBridgeRuntime(in: directory) { upstream }
            try await restored.load()
            let pinned = try await restored.execute(.wait, args: ["taskId": task, "after": start["cursor"]], configurationID: owner)
            #expect(pinned["turnId"] == .string(first) && pinned["result"] == "First")
            let latest = try await restored.execute(.wait, args: ["taskId": task], configurationID: owner)
            #expect(latest["turnId"] == .string(second) && latest["result"] == "Second" && latest["freshness"] == "current")
            await restored.shutdown()
        }
    }

    @Test func crossTurnFormWaitsForOlderPagesAndIgnoresReplayedTurnEvents() async throws {
        let upstream = BridgeFixture()
        try await withTask(upstream: upstream) { runtime, owner, start, directory, preferences in
            let task = start["taskId"], turn = start["turnId"]
            let older = question("older", titles: ["Earlier form?"])
            let sibling = question("sibling", titles: ["Another earlier form?"])
            let recent = question("recent", titles: ["Recent form?"])
            let filler: BridgeJSON = ["type": "reasoning"]
            try upstream.setHistory(start.required("turnId"), items: [older, sibling] + Array(repeating: filler, count: 70) + [recent])
            let completion: BridgeJSON = ["method": "turn/completed", "params": ["threadId": task, "turn": ["id": turn, "status": "completed"]]]
            try await runtime.receive(completion)
            await runtime.shutdown()
            let restored = try preferences.makeBridgeRuntime(in: directory) { upstream }
            try await restored.load()
            let wait: BridgeJSON = ["taskId": task, "timeoutSeconds": .integer(0)]
            let initial = try await restored.execute(.wait, args: wait, configurationID: owner)
            #expect(initial["hasMore"] == .bool(true) && initial["nextAction"] == .null)
            let request = try #require(initial["pendingRequests"].elements.first)
            let args: BridgeJSON = ["taskId": task, "requestId": request["requestId"]]
            let answer: BridgeJSON = ["action": "accept", "content": ["q1": "yes"]]
            let early = await #expect(throws: BridgeFailure.self) { try await restored.respond(args, configurationID: owner, response: answer) }
            #expect(early?.code == "history_reconciling")
            let ready = try await restored.execute(.wait, args: wait, configurationID: owner)
            #expect(ready["pendingRequests"].elements.count == 3 && ready["nextAction"] != .null)
            let sent = try await restored.respond(args, configurationID: owner, response: answer)
            try #require(sent["turnId"] != turn)
            try await restored.receive(["method": "turn/started", "params": ["threadId": task, "turn": ["id": turn]]])
            try await restored.receive(completion)
            var latest = try await restored.execute(.wait, args: wait, configurationID: owner)
            for _ in 0 ..< 3 where latest["hasMore"] == .bool(true) {
                latest = try await restored.execute(.wait, args: wait, configurationID: owner)
            }
            #expect(latest["turnId"] == sent["turnId"])
            #expect(latest["pendingRequests"].elements.compactMap { $0["summary"].text }.sorted() == ["Another earlier form?", "Earlier form?"])
            await restored.shutdown()
        }
    }

    @Test func lateFailureWakesThePreviousTurnsReaderAndPreservesTheCurrentTurn() async throws {
        let upstream = BridgeFixture()
        try await withTask(upstream: upstream) { runtime, owner, start, _, _ in
            let task = start["taskId"], previous = start["turnId"]
            let args: BridgeJSON = ["taskId": task, "after": start["cursor"]]
            async let waiting = runtime.execute(.wait, args: args, configurationID: owner)
            try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) {
                await runtime.waiters.count == 1
            })

            let successor = try upstream.call("turn/start", ["threadId": task])["turn"]
            try await runtime.receive(["method": "turn/started", "params": ["threadId": task, "turn": successor]])
            try #require(await runtime.waiters.count == 1)
            let reason = "The previous turn failed"
            try upstream.setHistory(start.required("turnId"), items: [], failure: reason)
            try await runtime.receive(["method": "turn/completed", "params": ["threadId": task, "turn": [
                "id": previous, "status": "failed", "error": ["message": .string(reason)]
            ]]])

            try #require(await runtime.waiters.isEmpty)
            let failed = try await waiting
            #expect(failed["turnId"] == previous && failed["status"] == "failed")
            #expect(failed["events"] == [["type": "failed", "message": .string(reason)]])
            #expect(failed["failureMessage"] == .string(reason))
            let latest = try await runtime.execute(.wait, args: ["taskId": task, "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(latest["turnId"] == successor["id"] && latest["status"] == "running")
        }
    }

    @Test(arguments: [false, true]) func latestWaitReconcilesAnUnconfirmedFollowUpAfterRestart(delivered: Bool) async throws {
        let followUpAttempts = OSAllocatedUnfairLock(initialState: 0)
        let upstream = BridgeFixture(lostTurnResponseNumber: delivered ? 2 : nil) { method, params in
            if method == "turn/start", params["input"].elements.first?["text"] == "Fix it" {
                followUpAttempts.withLock { $0 += 1 }
                if !delivered {
                    throw AppServerError.serverConnectionClosed
                }
            }
        }
        try await withTask(upstream: upstream) { runtime, owner, start, directory, preferences in
            let task = start["taskId"]
            let first = try start.required("turnId")
            upstream.setHistory(first, items: [["type": "agentMessage", "phase": "final_answer", "text": "First answer"]])
            let args: BridgeJSON = ["taskId": task, "message": "Fix it", "operationId": "follow-up"]
            let lost = await #expect(throws: BridgeFailure.self) { try await runtime.execute(.reply, args: args, configurationID: owner) }
            try #require(lost?.code == "outcome_unknown")
            await runtime.shutdown()

            let wait: BridgeJSON = ["taskId": task, "timeoutSeconds": .integer(0)]
            let offline = try preferences.makeBridgeRuntime(in: directory) { throw AppServerError.serverConnectionClosed }
            try await offline.load()
            await #expect(throws: AppServerError.self) { try await offline.execute(.wait, args: wait, configurationID: owner) }
            await offline.shutdown()

            let restored = try preferences.makeBridgeRuntime(in: directory) { upstream }
            try await restored.load()
            let pinned: BridgeJSON = ["taskId": task, "after": start["cursor"], "timeoutSeconds": .integer(0)]
            let past = try await restored.execute(.wait, args: pinned, configurationID: owner)
            #expect(past["turnId"] == .string(first) && past["result"] == "First answer")
            if !delivered {
                let uncertain = await #expect(throws: BridgeFailure.self) { try await restored.execute(.wait, args: wait, configurationID: owner) }
                #expect(uncertain?.code == "outcome_unknown")
                // 另一个客户端也可以开启下一轮, 观察到它不能证明原追问已送达
                _ = try upstream.call("turn/start", ["threadId": task])
            }
            let page = try upstream.call("thread/turns/list", ["threadId": task])
            let next = try #require(page["data"].elements.first?["id"].text)
            try #require(next != first)
            upstream.setHistory(next, items: [["type": "agentMessage", "phase": "final_answer", "text": "Second answer"]])
            for _ in 0 ..< 2 {
                let latest = try await restored.execute(.wait, args: wait, configurationID: owner)
                #expect(latest["turnId"] == .string(next) && latest["status"] == "completed")
                #expect(latest["freshness"] == "current" && latest["result"] == "Second answer")
            }
            let retry = await #expect(throws: BridgeFailure.self) { try await restored.execute(.reply, args: args, configurationID: owner) }
            #expect(retry?.code == "outcome_unknown")
            #expect(followUpAttempts.withLock { $0 } == 1)
            let history = try await restored.execute(.wait, args: ["taskId": task, "turnId": .string(first)], configurationID: owner)
            #expect(history["turnId"] == .string(first) && history["result"] == "First answer")
            await restored.shutdown()
        }
    }

    @Test func retryAfterCancellationStartsTheFirstTurnOnTheExistingThread() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let upstream = BridgeFixture { method, _ in
            if method == "thread/start" {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await runtime.setEnabled(true)
        let owner = try await runtime.createConfiguration(name: "client").id
        let args: BridgeJSON = ["workspace": .string(directory.url.path), "prompt": "test", "operationId": "start"]
        let first = Task { try await runtime.execute(.start, args: args, configurationID: owner) }
        await #expect(throws: CancellationError.self) { try await first.value }
        let record = try #require(try await runtime.execute(.list, args: [:], configurationID: owner)["tasks"].elements.first)
        #expect(record["turnId"] == .null && upstream.answer == nil)
        await runtime.shutdown()
        let restored = try preferences.makeBridgeRuntime(in: directory.url) { upstream }
        try await restored.load()
        let receipt = try await restored.execute(.start, args: args, configurationID: owner)
        #expect(upstream.starts == 1 && receipt["taskId"] == record["taskId"] && receipt["turnId"] != .null)
        await restored.shutdown()
    }

    // MARK: - 分页答复与表单

    @Test func splitOutOfOrderRepliesCloseAnOpenFormOnlyWhenComplete() async throws {
        try await withTask { runtime, owner, start, _, _ in
            try await emit(reply(item: "q", index: 1), to: runtime, start: start)
            let q = question("q", titles: ["First?", "Second?"])
            try await emit(q, to: runtime, start: start)
            try await emit(reply(item: "q", index: 1), to: runtime, start: start)
            let wait: BridgeJSON = ["taskId": start["taskId"], "timeoutSeconds": .integer(0)]
            let snapshot = try await runtime.execute(.wait, args: wait, configurationID: owner)
            try #require(snapshot["pendingRequests"].elements.count == 1)
            let command = try BridgeTool.respond.parse(snapshot["nextAction"]["arguments"])
            let final = try reply(item: "q", index: 0)
            let failure = await #expect(throws: BridgeFailure.self) {
                try await runtime.execute(command, configurationID: owner, modes: [.form]) { form in
                    #expect(form["message"] == "First?" && form["requestedSchema"]["required"] == ["q1"])
                    try await runtime.receive(["method": "item/completed", "params": ["threadId": start["taskId"], "turnId": start["turnId"], "item": final]])
                    return ["action": "cancel"]
                }
            }
            #expect(failure?.code == "request_closed")
            try await emit(q, to: runtime, start: start)
            #expect(try await runtime.execute(.wait, args: wait, configurationID: owner)["pendingRequests"] == [])
        }
    }

    @Test(arguments: [false, true]) func partialFormKeepsOnlyUnansweredOriginalIndices(completed: Bool) async throws {
        let upstream = BridgeFixture()
        try await withTask(upstream: upstream) { runtime, owner, start, _, _ in
            let task = start["taskId"], turn = start["turnId"]
            let group = question("q", titles: ["First?", "Second?", "Third?"])
            let first = try reply(item: "q", index: 0)
            let second = try reply(item: "q", index: 1)
            try await emit(group, to: runtime, start: start)
            try await emit(first, to: runtime, start: start)
            let page = try await runtime.execute(.wait, args: ["taskId": task, "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(page["pendingRequests"].elements.first?["summary"] == "Second?\nThird?")
            let command = try BridgeTool.respond.parse(page["nextAction"]["arguments"])
            let receipt = try await runtime.execute(command, configurationID: owner, modes: [.form]) { form in
                let fields = form["requestedSchema"]["properties"]
                #expect(fields["q1"] == .null && fields["q2"]["title"] == "Second?" && fields["q3"]["title"] == "Third?")
                if completed {
                    // 第二题的答复只出现在结束后的历史补读里
                    try upstream.setHistory(start.required("turnId"), items: [group, first, second])
                    try await runtime.receive(["method": "turn/completed", "params": ["threadId": task, "turn": ["id": turn, "status": "completed"]]])
                } else {
                    try await runtime.receive(["method": "item/completed", "params": ["threadId": task, "turnId": turn, "item": second]])
                }
                return ["action": "accept", "content": ["q2": "stale", "q3": "third answer"]]
            }
            #expect(receipt["status"] == "submitted")
            let sent = try #require(upstream.answer?["params"]["input"].elements.first)
            #expect(BridgeAsyncQuestions.replyIndices(in: ["id": "sent", "type": "userMessage", "content": [sent]]) == ["q": [2]])
            #expect(sent["text"].text?.contains("third answer") == true)
        }
    }

    @Test(arguments: [false, true])
    func terminalTurnDiscoveredByQueryClosesRPCAndReturnsFinalText(startFollowUp: Bool) async throws {
        let upstream = BridgeFixture { method, _ in
            if method == "turn/interrupt" {
                throw AppServerError.serverError(.init(code: -32000, message: "Turn already finished", data: nil))
            }
        }
        try await withTask(upstream: upstream) { runtime, owner, start, _, _ in
            let task = start["taskId"], turn = start["turnId"]
            let wait: BridgeJSON = ["taskId": task, "turnId": turn, "timeoutSeconds": .integer(0)]
            try await emit(["type": "agentMessage", "id": "draft", "text": "Working"], to: runtime, start: start)
            try await runtime.receive(["method": "item/tool/requestUserInput", "id": .integer(40), "params": [
                "threadId": task, "turnId": turn, "questions": [["id": "choice", "question": "Which?"]]
            ]])
            let pending = try await runtime.execute(.wait, args: wait, configurationID: owner)
            try #require(pending["status"] == "waiting" && pending["nextAction"]["arguments"]["requestId"].text != nil)
            try upstream.setHistory(start.required("turnId"), items: [["type": "agentMessage", "phase": "final_answer", "text": "Final answer"]])
            if startFollowUp {
                let next = try await runtime.execute(.reply, args: ["taskId": task, "message": "Next", "operationId": "follow-up"], configurationID: owner)
                #expect(next["turnId"] != turn)
            } else {
                let result = try await runtime.execute(.interrupt, args: ["taskId": task, "turnId": turn], configurationID: owner)
                #expect(result["status"] == "completed")
                let completed = try await runtime.execute(.list, args: ["status": "completed"], configurationID: owner)
                #expect(completed["tasks"].elements.first?["taskId"] == task)
            }
            let snapshot = try await runtime.execute(.wait, args: wait, configurationID: owner)
            #expect(snapshot["status"] == "completed" && snapshot["pendingRequests"] == [] && snapshot["nextAction"] == .null)
            #expect(snapshot["result"] == "Final answer" && snapshot["freshness"] == "current" && snapshot["hasMore"] == .bool(false))
            let error = await #expect(throws: BridgeFailure.self) {
                try await runtime.respond(pending["nextAction"]["arguments"], configurationID: owner, response: ["action": "accept", "content": ["choice": "yes"]])
            }
            #expect(error?.code == "request_closed")
        }
    }

    @Test func finalAnswerPagesRestartOnlyWhenDeliveredTextChanges() async throws {
        let upstream = BridgeFixture { method, _ in
            if method == "turn/interrupt" {
                throw AppServerError.serverError(.init(code: -32000, message: "Turn already finished", data: nil))
            }
        }
        try await withTask(upstream: upstream) { runtime, owner, start, _, _ in
            let task = start["taskId"]
            let fallback = String(repeating: "a", count: 20000)
            let final = String(repeating: "b", count: 20000)
            let replacement: BridgeJSON = ["type": "agentMessage", "id": "final", "phase": "final_answer", "text": .string(final)]
            try await emit(["type": "agentMessage", "id": "draft", "text": "Working"], to: runtime, start: start)
            try await emit(["type": "agentMessage", "id": "early", "text": .string(fallback)], to: runtime, start: start)
            let stopped = try await runtime.execute(.interrupt, args: ["taskId": task, "turnId": start["turnId"]], configurationID: owner)
            try #require(stopped["status"] == "completed")
            let first = try await runtime.execute(.wait, args: ["taskId": task, "after": start["cursor"], "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(first["warning"] == .null)
            try #require(first["result"].text == String(fallback.prefix(16384)))
            try await emit(["type": "agentMessage", "id": "early", "phase": "final_answer", "text": .string(fallback)], to: runtime, start: start)
            let same = try await runtime.execute(.wait, args: ["taskId": task, "after": first["nextCursor"], "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(same["warning"] == .null && same["result"].text == String(fallback.dropFirst(16384)))
            try await emit(replacement, to: runtime, start: start)
            let restarted = try await runtime.execute(.wait, args: ["taskId": task, "after": first["nextCursor"], "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(restarted["warning"] == "cursor_expired" && restarted["hasMore"] == .bool(true))
            #expect(restarted["result"].text == String(final.prefix(16384)))
            #expect(restarted["events"].elements.map { $0["itemId"] } == ["early", "final"])
            let other = try await runtime.execute(.wait, args: ["taskId": task, "after": same["nextCursor"], "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(other["warning"] == "cursor_expired" && other["result"] == restarted["result"])
            #expect(other["events"].elements.map { $0["itemId"] } == ["final"])
            var legacy = try BridgeCursor.decode(first.required("nextCursor"))
            legacy.resultVersion = nil
            let recovered = try await runtime.execute(.wait, args: ["taskId": task, "after": legacy.encoded, "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(recovered == restarted)
            let unread = try await runtime.execute(.wait, args: ["taskId": task, "after": start["cursor"], "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(unread["warning"] == .null && unread["result"] == restarted["result"])
            #expect(unread["events"].elements.compactMap { $0["itemId"].text } == ["draft", "early", "early", "final"])
            try await emit(replacement, to: runtime, start: start)
            let last = try await runtime.execute(.wait, args: ["taskId": task, "after": restarted["nextCursor"], "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(last["warning"] == .null && last["hasMore"] == .bool(false))
            #expect(last["result"].text == String(final.dropFirst(16384)))
            #expect(last["events"].elements.map { $0["itemId"] } == ["final"])
        }
    }

    @Test(arguments: [false, true]) func requestCompletionPublishesEarlierDeltaFirst(resolvedUpstream: Bool) async throws {
        try await withTask { runtime, owner, start, _, _ in
            let task = start["taskId"], turn = start["turnId"]
            try await runtime.receive(["method": "item/tool/requestUserInput", "id": .integer(40), "params": [
                "threadId": task, "turnId": turn, "questions": [["id": "one", "question": "Which?"]]
            ]])
            let page = try await runtime.execute(.wait, args: ["taskId": task], configurationID: owner)
            let delta: BridgeJSON = "item/agentMessage/delta"
            try await runtime.receive(["method": delta, "params": ["threadId": task, "turnId": turn, "itemId": "i", "delta": "before"]])
            if resolvedUpstream {
                try await runtime.receive(["method": "serverRequest/resolved", "params": ["threadId": task, "requestId": .integer(40)]])
            } else {
                _ = try await runtime.respond(page["nextAction"]["arguments"], configurationID: owner, response: ["action": "decline"])
            }
            let next = try await runtime.execute(.wait, args: ["taskId": task, "after": page["nextCursor"], "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(next["events"].elements.map { $0["type"] } == [delta, resolvedUpstream ? "request_closed" : "response_submitted"])
        }
    }

    @Test func fullQuestionQueueRefillsAfterAnAnswerAndIgnoresClosedItems() async throws {
        let upstream = BridgeFixture()
        try await withTask(upstream: upstream) { runtime, owner, start, _, _ in
            let items = (1 ... 65).map { question(String($0), titles: ["Question " + String($0)]) }
            try upstream.setHistory(start.required("turnId"), items: items)
            for item in items {
                try await emit(item, to: runtime, start: start)
            }
            let task = start["taskId"]
            let wait: BridgeJSON = ["taskId": task, "timeoutSeconds": .integer(0)]
            func snapshot() async throws -> BridgeJSON {
                try await runtime.execute(.wait, args: wait, configurationID: owner)
            }
            func cancel(_ request: BridgeJSON) async throws {
                _ = try await runtime.respond(["taskId": task, "requestId": request["requestId"]], configurationID: owner, response: ["action": "cancel"])
            }
            let full = try await snapshot()
            try #require(full["pendingRequests"].elements.count == 64)
            #expect(full["pendingRequestWarning"] == "question_capacity_reached")
            let closed = try #require(full["pendingRequests"].elements.first { $0["summary"] == "Question 1" })
            try await cancel(closed)
            var page = try await snapshot()
            for _ in 0 ..< 4 where page["hasMore"] == .bool(true) && !page["pendingRequests"].elements.contains(where: { $0["summary"] == "Question 65" }) {
                page = try await snapshot()
            }
            let remaining = page["pendingRequests"].elements
            try #require(remaining.count == 64)
            #expect(remaining.contains { $0["summary"] == "Question 65" })
            for request in remaining {
                try await cancel(request)
            }
            try await emit(items[0], to: runtime, start: start)
            try await emit(question("66", titles: ["Question 66"]), to: runtime, start: start)
            let summaries = try await snapshot()["pendingRequests"].elements.map { $0["summary"] }
            #expect(summaries == ["Question 66"])
        }
    }

    @Test func longPollReturnsTheCloseEventFoundOnTheLastHistoryPage() async throws {
        let upstream = BridgeFixture()
        try await withTask(upstream: upstream) { runtime, owner, start, _, _ in
            let task = start["taskId"]
            let turn = try upstream.call("turn/start", ["threadId": task])["turn"].required("id")
            try await runtime.receive(["method": "turn/started", "params": ["threadId": task, "turn": ["id": .string(turn)]]])
            let question = question("q")
            try await emit(question, to: runtime, start: ["taskId": task, "turnId": .string(turn)])
            let progress: BridgeJSON = ["type": "agentMessage", "phase": "commentary", "text": "working"]
            try upstream.setHistory(turn, items: [question, reply(item: "q", index: 0)] + Array(repeating: progress, count: 32))
            let first = try await runtime.execute(.wait, args: ["taskId": task], configurationID: owner)
            try #require(first["hasMore"] == .bool(true))
            let request = try #require(first["pendingRequests"].elements.first)

            let clock = ContinuousClock.now
            let next = try await runtime.execute(.wait, args: ["taskId": task, "after": first["nextCursor"], "timeoutSeconds": .integer(4)], configurationID: owner)
            #expect(clock.duration(to: .now) < .seconds(3))
            #expect(next["status"] == "running" && next["pendingRequests"] == [])
            #expect(next["events"] == [["type": "request_closed", "requestId": request["requestId"]]])
        }
    }

    @Test func terminalHistoryOutageRetriesAndDeliversTheFinalText() async throws {
        let upstream = BridgeFixture()
        try await withTask(upstream: upstream) { runtime, owner, start, directory, preferences in
            try upstream.setHistory(start.required("turnId"), items: [["type": "agentMessage", "phase": "final_answer", "text": "done"]])
            try await runtime.receive(["method": "turn/completed", "params": ["threadId": start["taskId"], "turn": ["id": start["turnId"], "status": "completed"]]])
            await runtime.shutdown()
            let available = OSAllocatedUnfairLock(initialState: false)
            let restored = try preferences.makeBridgeRuntime(in: directory) { purpose in
                #expect(purpose == .history)
                guard available.withLock({ $0 }) else { throw AppServerError.serverConnectionClosed }
                return upstream
            }
            try await restored.load()
            let first = try await restored.execute(.wait, args: ["taskId": start["taskId"], "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(first["hasMore"] == .bool(true) && first["result"] == .null && first["retryAfterSeconds"].int != nil)
            let cursor = first["nextCursor"]
            let tooSoon = await #expect(throws: BridgeFailure.self) {
                try await restored.execute(.wait, args: ["taskId": start["taskId"], "after": cursor, "timeoutSeconds": .integer(0)], configurationID: owner)
            }
            #expect(tooSoon?.code == "history_retry_later")
            available.withLock { $0 = true }
            let final = try await restored.execute(.wait, args: ["taskId": start["taskId"], "after": cursor], configurationID: owner)
            #expect(final["hasMore"] == .bool(false) && final["result"] == "done")
            await restored.shutdown()
        }
    }

    @Test func historyPollingStartsANewRetryCycleAfterThreeFailures() async throws {
        let upstream = BridgeFixture { method, _ in
            if method == "thread/items/list" {
                throw AppServerError.serverConnectionClosed
            }
        }
        try await withTask(upstream: upstream) { runtime, owner, start, _, _ in
            let task = start["taskId"]
            try await runtime.receive(["method": "turn/completed", "params": ["threadId": task, "turn": ["id": start["turnId"], "status": "completed"]]])
            let first = try await runtime.execute(.wait, args: ["taskId": task], configurationID: owner)
            try #require(first["retryAfterSeconds"].int == 1)
            let poll: BridgeJSON = ["taskId": task, "after": first["nextCursor"]]
            let second = try await runtime.execute(.wait, args: poll, configurationID: owner)
            #expect(second["retryAfterSeconds"].int == 2)
            let third = try await runtime.execute(.wait, args: poll, configurationID: owner)
            #expect(third["resultWarning"] == "history_unavailable" && third["hasMore"] == .bool(false))
            #expect(try await runtime.execute(.wait, args: poll, configurationID: owner)["resultWarning"] == "history_unavailable")

            try await Task.sleep(for: .seconds(4))
            let next = try await runtime.execute(.wait, args: ["taskId": task, "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(next["retryAfterSeconds"].int == 1 && next["hasMore"] == .bool(true))
        }
    }

    @Test(arguments: ["thread/turns/list", "thread/items/list"])
    func liveConnectionBackoffDoesNotDelayHistoryReads(method: String) async throws {
        let upstream = BridgeFixture { requested, _ in
            if requested == method {
                throw AppServerError.serverTimeout
            }
        }
        try await withTask(upstream: upstream) { original, owner, start, directory, preferences in
            try await original.receive(["method": "turn/completed", "params": ["threadId": start["taskId"], "turn": ["id": start["turnId"], "status": "completed"]]])
            await original.shutdown()
            let runtime = try preferences.makeBridgeRuntime(in: directory) { purpose in
                if purpose == .live(.openAIForm) {
                    throw AppServerError.serverConnectionClosed
                }
                return upstream
            }
            try await runtime.load()
            let args: BridgeJSON = ["workspace": .string(directory.path), "operationId": "extended", "prompt": "check"]
            await #expect(throws: AppServerError.self) {
                try await runtime.execute(.start, args: args, configurationID: owner, modes: [.openAIForm])
            }
            let snapshot = try await runtime.execute(.wait, args: ["taskId": start["taskId"], "timeoutSeconds": .integer(0)], configurationID: owner)
            #expect(snapshot["retryAfterSeconds"].int == 1)
            await runtime.shutdown()
        }
    }

    // MARK: - 连接取消与启动重试

    @Test func disconnectedTaskRetriesAfterAFailedResume() async throws {
        let resumes = OSAllocatedUnfairLock(initialState: 0)
        let upstream = BridgeFixture { method, _ in
            if method == "thread/resume" {
                let attempt = resumes.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    throw AppServerError.serverConnectionClosed
                }
            }
        }
        try await withTask(upstream: upstream) { runtime, _, start, _, _ in
            let task = try start.required("taskId")
            try upstream.setHistory(start.required("turnId"), items: [], running: true)
            let route = await runtime.route(for: task)
            await runtime.disconnect(route)
            let restored = try await waitForCondition(timeout: .seconds(6), pollInterval: .milliseconds(25)) {
                _ = await runtime.pollAndReconcile()
                return await runtime.subscriptions[task]?.isTrackingTask == true
            }
            #expect(restored && resumes.withLock { $0 } == 2)
        }
    }

    @Test func failedTurnLookupDuringRecoveryPreservesAnotherLiveApproval() async throws {
        let upstream = BridgeFixture()
        try await withTask(upstream: upstream) { previous, owner, _, directory, preferences in
            await previous.shutdown()
            let unavailable = OSAllocatedUnfairLock(initialState: false)
            let historyFailures = OSAllocatedUnfairLock(initialState: 0)
            let runtime = try preferences.makeBridgeRuntime(in: directory) { purpose in
                if purpose == .history, unavailable.withLock({ $0 }) {
                    historyFailures.withLock { $0 += 1 }
                    throw AppServerError.serverTimeout
                }
                return upstream
            }
            try await runtime.load()
            let start = try await runtime.execute(.start, args: ["workspace": .string(directory.path), "prompt": "second", "operationId": "second"], configurationID: owner)
            try await runtime.receive(["id": .integer(21), "method": "item/commandExecution/requestApproval", "params": [
                "threadId": start["taskId"], "turnId": start["turnId"], "itemId": "command", "command": "pwd", "cwd": .string(directory.path)
            ]])
            let snapshot = try await runtime.execute(.wait, args: ["taskId": start["taskId"]], configurationID: owner)
            let approval = snapshot["nextAction"]["arguments"]
            try #require(approval["requestId"].text != nil)
            unavailable.withLock { $0 = true }
            _ = await runtime.pollAndReconcile()
            #expect(historyFailures.withLock { $0 } == 1)
            _ = try await runtime.respond(approval, configurationID: owner, response: ["action": "decline"])
            #expect(upstream.answer == ["id": .integer(21), "result": ["decision": "decline"]])
            await runtime.shutdown()
        }
    }

    @Test func slowCancelledPeerPreservesAnotherApprovalAndAllowsNewHandshakes() async throws {
        let waiting = OSAllocatedUnfairLock(initialState: false)
        let entered = OSAllocatedUnfairLock(initialState: false)
        let delay = DispatchSemaphore(value: 0)
        let upstream = BridgeFixture { method, _ in
            guard method == "thread/start", waiting.withLock({ $0 }) else { return }
            entered.withLock { $0 = true }
            let deadline = ContinuousClock.now + .seconds(5)
            while delay.wait(timeout: .now() + .milliseconds(15)) == .timedOut {
                try AppServerRequestBudget.checkCurrent()
                guard ContinuousClock.now < deadline else { throw AppServerError.serverTimeout }
            }
            try AppServerRequestBudget.checkCurrent()
        }
        try await withTask(upstream: upstream) { runtime, owner, start, directory, _ in
            let host = BridgeHost(runtime: runtime)
            try await host.restore()
            try await runtime.receive(["id": .integer(31), "method": "item/commandExecution/requestApproval", "params": [
                "threadId": start["taskId"], "turnId": start["turnId"], "itemId": "item", "command": "pwd", "cwd": .string(directory.path), "reason": "Check?"
            ]])
            let snapshot = try await runtime.execute(.wait, args: ["taskId": start["taskId"]], configurationID: owner)
            let approval = snapshot["nextAction"]["arguments"]
            try #require(approval["requestId"].text != nil)
            let token = try await runtime.createConfigurationToken(name: "client A")
            let peer = BridgePeer(runtime: runtime, output: { _ in })
            let hello: BridgeJSON = ["credential": .string(token), "session": ["version": "2025-11-25"], "initialized": .bool(true)]
            try await peer.accept(hello.data())
            let endpoint = try BridgeEndpoint(in: directory)
            waiting.withLock { $0 = true }
            let args: BridgeJSON = ["workspace": .string(directory.path), "prompt": "test", "operationId": "second"]
            let startCall: BridgeJSON = ["jsonrpc": "2.0", "id": .integer(9), "method": "tools/call", "params": ["name": "codex_start", "arguments": args]]
            try await peer.accept(startCall.data())
            let deadline = ContinuousClock.now + .seconds(3)
            while !entered.withLock({ $0 }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(entered.withLock { $0 })
            try await Task.detached {
                let fd = try BridgeIPC.connect(to: endpoint, hello: ["credential": .string(token)])
                defer { Darwin.close(fd) }
                var timeout = timeval(tv_sec: 1, tv_usec: 0)
                try #require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0)
                let initialize: BridgeJSON = ["jsonrpc": "2.0", "id": .integer(1), "method": "initialize", "params": ["protocolVersion": "2025-11-25"]]
                try BridgeIPC.write(initialize.data() + Data([10]), to: fd)
                #expect(try BridgeTransportTests.readFrame(fd)?["result"]["protocolVersion"] == "2025-11-25")
            }.value
            await peer.close()
            delay.signal()
            _ = try await runtime.respond(approval, configurationID: owner, response: ["action": "decline"])
            #expect(upstream.answer == ["id": .integer(31), "result": ["decision": "decline"]])
            #expect(upstream.starts == 2)
            await host.stop()
        }
    }

    @Test(arguments: [false, true]) func startupWriteLockRetriesUnlessStopped(stop: Bool) async throws {
        try await withTask { runtime, _, _, directory, preferences in
            await runtime.shutdown()
            let db = try BridgeSQLite(url: BridgeStore.databaseURL(in: directory))
            try db.run("BEGIN IMMEDIATE")
            let restored = try preferences.makeBridgeRuntime(in: directory) { BridgeFixture() }
            let host = BridgeHost(runtime: restored)
            let attempt = Task { try await host.restore() }
            try await Task.sleep(for: .milliseconds(2200))
            if stop {
                await host.stop()
            }
            try db.run("ROLLBACK")
            if stop {
                await #expect(throws: CancellationError.self) { try await attempt.value }
            } else {
                try await attempt.value
            }
            let endpoint = try BridgeEndpoint(in: directory)
            #expect(FileManager.default.fileExists(atPath: endpoint.path) == !stop)
            #expect(restored.isEnabled)
            await host.stop()
        }
    }
}
