import Foundation

extension BridgeRuntime {
    func ensureBuffer(_ turn: String, task: String) -> BridgeTurnEvents {
        if let buffer = buffers[turn] {
            return buffer
        }
        if buffers.count >= 64, let oldest = buffers.min(by: { $0.value.updated < $1.value.updated })?.key {
            buffers.removeValue(forKey: oldest)
        }
        let buffer = BridgeTurnEvents(task: task)
        buffers[turn] = buffer
        return buffer
    }

    // MARK: - 上游通知与请求

    func applyLiveEvent(_ message: BridgeJSON, method: String, taskID: String) throws {
        let params = message["params"]
        guard let subscription = subscriptions[taskID] else { return }
        if case let .retiring(retiring) = subscription {
            try handleRetiredTask(taskID, turn: retiring, method: method, message: message)
            return
        }
        guard let record = try taskRecord(for: taskID) else { return }
        // 关闭通知可能缺少轮次信息, 按请求 ID 找到原轮次再发布关闭事件
        if method == "serverRequest/resolved" {
            if let request = requests.resolveRPC(task: taskID, id: params["requestId"]) {
                append(task: taskID, turn: request.turn, event: ["type": "request_closed", "requestId": .string(request.id)])
            }
            return
        }
        let threadTurn = method == "thread/status/changed" ? record.latestTurnID : nil
        guard let turn = params["turnId"].text ?? params["turn"]["id"].text ?? threadTurn else {
            if method == BridgeRPCRequest.Method.elicitation.rawValue, message["id"].rpcID != nil {
                try connection(for: taskID)?.answer(.elicitation, id: message["id"], result: ["action": "cancel", "content": .null, "_meta": .null])
            }
            return
        }
        try receiveTurnEvent(message, method: method, record: record, turn: turn, subscription: subscription)
    }

    private func receiveTurnEvent(
        _ message: BridgeJSON,
        method: String,
        record: BridgeTaskRecord,
        turn: String,
        subscription: ThreadSubscription
    ) throws {
        let params = message["params"]
        let taskID = record.id
        let isDelta = method == "item/agentMessage/delta" || method == "item/commandExecution/outputDelta"
        if !isDelta {
            flushDelta(turn)
        }
        if message["id"].rpcID != nil {
            try receiveRequest(method, rpcID: message["id"], params: params, record: record, turn: turn, subscription: subscription)
            return
        }
        let item = params["item"]
        var event: BridgeJSON
        switch method {
        case "turn/started":
            try receiveTurnStart(record, turn: turn)
            event = ["type": "turn_started"]
        case "turn/completed":
            event = try receiveTurnCompletion(params["turn"], record: record, turn: turn)
        case "item/started", "item/completed":
            try receiveItem(item, method: method, record: record, turn: turn)
            event = ["type": .string(method), "itemType": item["type"], "itemId": item["id"]]
        case "turn/plan/updated":
            let steps = params["plan"].elements.prefix(32).map { step -> BridgeJSON in
                ["step": .string(String((step["step"].text ?? "").prefix(160))), "status": step["status"]]
            }
            event = ["type": "plan_updated", "steps": .array(steps)]
        case "item/agentMessage/delta", "item/commandExecution/outputDelta":
            guard let delta = params["delta"].text, !delta.isEmpty else { return }
            let previous = ensureBuffer(turn, task: taskID).delta
            let itemID = params["itemId"]
            // 同一执行项的连续输出从首段开始计时, 避免每次追加内容都推迟发布
            if let previous, previous.kind == method, previous.item == itemID {
                let sample = (previous.text + String(delta.prefix(512))).suffix(1024)
                buffers[turn]?.delta = .init(kind: method, item: itemID, text: String(sample), since: previous.since)
            } else {
                flushDelta(turn)
                buffers[turn]?.delta = .init(kind: method, item: itemID, text: String(delta.prefix(1024)), since: Date())
            }
            return
        case "thread/status/changed":
            try applyActiveStatus(Self.activeStatus(params["status"]), to: taskID)
            event = ["type": "thread_status", "state": params["status"]["type"]]
        default: return
        }
        append(task: taskID, turn: turn, event: event)
    }

    /// 旧轮次的完成通知仍可补齐答复, 但不能覆盖当前轮次的状态
    private func receiveTurnCompletion(_ details: BridgeJSON, record: BridgeTaskRecord, turn: String) throws -> BridgeJSON {
        let status = BridgeTurnStatus(upstream: details["status"])
        var completed = record
        if record.latestTurnID == nil || record.latestTurnID == turn {
            try setStatus(status, taskID: record.id, turnID: turn)
            completed.updateTurn(turn, status: status)
        }
        _ = ensureBuffer(turn, task: record.id)
        for item in details["items"].elements {
            try receiveCompletedItem(item, record: completed, turn: turn, acceptsQuestions: status == .completed)
        }
        var event: BridgeJSON = ["type": .string(status.rawValue)]
        if let error = details["error"]["message"].text {
            let message = String(error.prefix(1024))
            buffers[turn]?.failureMessage = message
            event = ["type": .string(status.rawValue), "message": .string(message)]
        }
        return event
    }

    private func receiveTurnStart(_ record: BridgeTaskRecord, turn: String) throws {
        guard let previous = record.latestTurnID else {
            try setStatus(.running, taskID: record.id, turnID: turn)
            return
        }
        if previous == turn {
            if !record.status.isTerminal {
                try setStatus(.running, taskID: record.id, turnID: turn)
            }
            return
        }
        try refreshLatestTurnStatus(for: record.id, startedTurn: turn)
    }

    private func handleRetiredTask(_ taskID: String, turn retiring: String, method: String, message: BridgeJSON) throws {
        if message["id"].rpcID != nil {
            if let known = BridgeRPCRequest.Method(rawValue: method) {
                try connection(for: taskID)?.answer(known, id: message["id"], result: known.declinedResult)
            } else {
                try connection(for: taskID)?.reject(method, id: message["id"])
            }
        } else if method == "turn/completed", message["params"]["turn"]["id"].text == retiring {
            unsubscribeRetiredTask(taskID)
        }
    }

    // MARK: - 执行项与异步提问

    private func receiveItem(_ item: BridgeJSON, method: String, record: BridgeTaskRecord, turn: String) throws {
        if record.latestTurnID == turn, record.status.isActive, item["type"] == "fileChange", let itemID = item["id"].text {
            let paths = method == "item/started" ? BridgeRPCRequest.changedPaths(in: item, workspace: record.workspace) : nil
            requests.recordFiles(paths, item: itemID, in: BridgeTurnKey(task: record.id, turn: turn))
        }
        if method == "item/completed" {
            _ = ensureBuffer(turn, task: record.id)
            try receiveCompletedItem(item, record: record, turn: turn, acceptsQuestions: true)
        }
    }

    private func receiveCompletedItem(_ item: BridgeJSON, record: BridgeTaskRecord, turn: String, acceptsQuestions: Bool) throws {
        buffers[turn]?.captureAnswer(item)
        guard acceptsQuestions, record.latestTurnID == turn else { return }
        for (itemID, indices) in BridgeAsyncQuestions.replyIndices(in: item) {
            if buffers[turn]?.liveReplies[itemID] == nil, buffers[turn]?.liveReplies.count == 64,
               let evicted = buffers[turn]?.liveReplies.keys.first {
                buffers[turn]?.liveReplies[evicted] = nil
                buffers[turn]?.needsHistory = true
            }
            buffers[turn]?.liveReplies[itemID, default: []].formUnion(indices)
            if let pending = requests.question(task: record.id, item: itemID), pending.turn == turn,
               case let .message(group, origin) = pending.source {
                let answered = requests.includeAnswers(buffers[turn]?.liveReplies[itemID] ?? [], for: pending.id)
                try receiveQuestions(group, record: record, turn: turn, origin: origin, answered: answered)
            }
        }
        guard let group = BridgeAsyncQuestions(item), try !store.isQuestionClosed(task: record.id, item: group.itemID, turn: turn) else { return }
        try receiveQuestions(group, record: record, turn: turn, origin: turn, answered: buffers[turn]?.liveReplies[group.itemID] ?? [])
    }

    private func closeAnsweredQuestion(_ group: BridgeAsyncQuestions, record: BridgeTaskRecord, turn: String, origin: String) throws {
        let task = record.id
        let key = try BridgeOperationKey.question(record.configurationID, task: task, origin: origin, item: group.itemID)
        let store = try store
        do {
            try store.db.transaction {
                try store.markQuestionClosed(task: task, item: group.itemID, turn: turn)
                try store.release(key)
            }
            if let request = requests.question(task: task, item: group.itemID), request.turn == turn {
                requests.close(request.id)
                append(task: task, turn: turn, event: ["type": "request_closed", "requestId": .string(request.id)])
            }
            buffers[turn]?.liveReplies[group.itemID] = nil
        } catch {
            buffers[turn]?.needsHistory = true
            throw error
        }
    }

    func receiveQuestions(
        _ questions: BridgeAsyncQuestions,
        record: BridgeTaskRecord,
        turn: String,
        origin: String,
        answered: Set<Int>
    ) throws {
        if questions.isAnswered(by: answered) {
            try closeAnsweredQuestion(questions, record: record, turn: turn, origin: origin)
            return
        }
        guard record.latestTurnID == turn, record.status.isActive || record.status == .completed,
              requests.question(task: record.id, item: questions.itemID) == nil else { return }
        var request = BridgePendingRequest(id: UUID().uuidString, source: .message(questions, origin: origin), task: record.id, turn: turn)
        let key = try BridgeOperationKey.question(record.configurationID, task: record.id, origin: origin, item: questions.itemID)
        request.answered = answered
        request.submissionUncertain = try store.isPending(key)
        guard requests.insert(request) else {
            buffers[turn]?.hasDeferredQuestions = true
            try store.carryQuestion(task: record.id, item: questions.itemID, from: origin, to: turn)
            return
        }
        append(task: record.id, turn: turn, event: ["type": "input_requested", "requestId": .string(request.id)])
    }

    func flushDelta(_ turn: String) {
        guard let buffer = buffers[turn], let delta = buffer.delta else { return }
        buffers[turn]?.delta = nil
        publish(task: buffer.task, turn: turn, event: ["type": .string(delta.kind), "itemId": delta.item, "summary": .string(delta.text)])
    }

    private func receiveRequest(
        _ method: String,
        rpcID: BridgeJSON,
        params: BridgeJSON,
        record: BridgeTaskRecord,
        turn: String,
        subscription: ThreadSubscription
    ) throws {
        guard let method = BridgeRPCRequest.Method(rawValue: method) else {
            try connection(for: record.id)?.reject(method, id: rpcID)
            append(task: record.id, turn: turn, event: ["type": "request_declined", "reason": "unsupported_capability"])
            return
        }
        guard let configuration = configurations.first(where: { $0.id == record.configurationID }) else {
            try connection(for: record.id)?.reject(method.rawValue, id: rpcID)
            return
        }
        let encodedBytes = try params.data().count
        let meta = params["_meta"]
        let isInputForm = method == .elicitation && params["mode"] != "url" && meta["codex_approval_kind"] == .null
            && (meta["persist"] == .null || params["requestedSchema"]["properties"].fields?.isEmpty == false)
        var reason: BridgeJSON = "unsupported_or_unauthorized_request"
        if encodedBytes > (isInputForm ? 1024 * 1024 : 32 * 1024) {
            reason = "request_too_large"
        } else if record.latestTurnID == turn, record.status.isActive, let rpc = BridgeRPCRequest(
            id: rpcID, method: method, params: params, permissions: configuration.permissions,
            changedPaths: requests.changedPaths(item: params["itemId"].text, in: BridgeTurnKey(task: record.id, turn: turn)), encodedBytes: encodedBytes
        ), subscription.permits(rpc) {
            let request = BridgePendingRequest(id: UUID().uuidString, source: .rpc(rpc), task: record.id, turn: turn)
            if requests.insert(request) {
                append(task: record.id, turn: turn, event: ["type": .string(rpc.isApproval ? "approval_requested" : "input_requested"), "requestId": .string(request.id)])
                return
            }
            reason = "request_capacity_reached"
        }
        try sendRPCResponse(method.declinedResult, to: method, id: rpcID, task: record.id)
        append(task: record.id, turn: turn, event: ["type": "request_declined", "reason": reason])
    }

    // MARK: - 事件发布与等待

    func append(task: String, turn: String, event: BridgeJSON) {
        flushDelta(turn)
        publish(task: task, turn: turn, event: event)
    }

    private func publish(task: String, turn: String, event: BridgeJSON) {
        _ = ensureBuffer(turn, task: task)
        buffers[turn]?.append(event)
        for (id, waiter) in waiters where waiter.turn == turn {
            wake(id)
        }
    }

    /// 事件到达时可能恰好超时或取消, 先移除等待者可防止同一个 continuation 被恢复两次
    func wake(_ id: UUID) {
        waiters.removeValue(forKey: id)?.continuation.resume()
    }

    func waitForTurnUpdate(task: String, turn: String, seconds: Int) async throws {
        guard waiters.count < 128 else { throw BridgeFailure("capacity_reached") }
        let id = UUID()
        let timer = Task {
            try await Task.sleep(for: .seconds(seconds))
            wake(id)
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in waiters[id] = Waiter(task: task, turn: turn, continuation: continuation) }
        } onCancel: { Task { await self.wake(id) } }
        try Task.checkCancellation()
    }

    // MARK: - 等待目标与历史补读

    private enum LatestWaitTurn {
        case current, observed(BridgeJSON), unavailable(BridgeHistoryStatus)
    }

    private func latestTurnForWait(_ record: BridgeTaskRecord, previous: String) throws -> LatestWaitTurn {
        if let retry = deferredTurnRetry(for: record.id) {
            return .unavailable(.retry(at: retry))
        }
        let clientReply = try store.hasUnconfirmedClientReply(for: record)
        let formReply = try store.hasUnconfirmedQuestionReply(for: record)
        guard clientReply || formReply || subscriptions[record.id]?.isTrackingTask != true else { return .current }
        let buffer = ensureBuffer(previous, task: record.id)
        if !clientReply, let retry = buffer.historyRetry, retry.deadline > .now {
            return .unavailable(retry.status)
        }
        let entry: BridgeJSON
        do {
            guard let latest = try readTurn(in: record.id) else { return .unavailable(.unavailable) }
            entry = latest
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if clientReply {
                throw error
            }
            let retry = BridgeHistoryRetry(after: buffer.historyRetry)
            buffers[previous]?.historyRetry = retry
            return .unavailable(retry.status)
        }
        guard let latest = entry["id"].text else { return .unavailable(.unavailable) }
        if latest == previous {
            if clientReply {
                throw BridgeFailure("outcome_unknown", "No later turn is visible yet. Retry codex_wait with taskId only.")
            }
        } else if formReply {
            _ = try recoverHistoryIfNeeded(record: record, turn: previous, state: record.status, knownEntry: nil)
            if try taskRecord(for: record.id)?.latestTurnID == previous {
                // 发现新轮次后可以继续读取, 原表单仍要等投递结果确认后才能关闭
                return .observed(entry)
            }
        }
        try setStatus(BridgeTurnStatus(upstream: entry["status"]), taskID: record.id, turnID: latest)
        return .observed(entry)
    }

    func wait(
        task taskID: String,
        turn requestedTurn: String?,
        after: String?,
        seconds: Int,
        configurationID: UUID,
        modes: Set<BridgeElicitationMode>
    ) async throws -> BridgeJSON {
        var record = try requireTask(taskID, configurationID: configurationID)
        let supplied = try after.map(BridgeCursor.decode)
        if (requestedTurn ?? supplied?.turn ?? record.latestTurnID) == record.latestTurnID, let retry = deferredTurnRetry(for: taskID), retry <= .now {
            do { try reconcileResumedThread(taskID) } catch is CancellationError { throw CancellationError() } catch {}
            record = try requireTask(taskID, configurationID: configurationID)
        }
        var observed: BridgeJSON?
        if let previous = record.latestTurnID, requestedTurn == nil, after == nil, !record.status.isActive, !deletedThreads.contains(taskID) {
            switch try latestTurnForWait(record, previous: previous) {
            case .current: break
            case let .observed(entry): observed = entry
            case let .unavailable(history):
                let buffer = ensureBuffer(previous, task: taskID)
                let cursor = BridgeCursor(epoch: buffer.epoch, task: taskID, turn: previous, sequence: buffer.sequence)
                return snapshot(for: record, turn: previous, state: record.status, cursor: cursor, expired: false, history: history, modes: modes)
            }
            record = try requireTask(taskID, configurationID: configurationID)
        } else if record.latestTurnID == nil {
            guard deferredTurnRetry(for: taskID) == nil else { throw BridgeFailure("bridge_reconnecting") }
            try refreshLatestTurnStatus(for: taskID)
            record = try requireTask(taskID, configurationID: configurationID)
        }
        guard let turn = requestedTurn ?? supplied?.turn ?? observed?["id"].text ?? record.latestTurnID else { throw BridgeFailure("turn_not_found") }
        if let supplied, supplied.task != taskID || supplied.turn != turn {
            throw BridgeFailure("invalid_cursor")
        }
        var details = try observed.map { (status: BridgeTurnStatus(upstream: $0["status"]), entry: Optional($0)) } ?? turnDetails(for: turn, in: record)
        let buffer = ensureBuffer(turn, task: taskID)
        // 首次等待或游标失效时跳过已有事件, 状态和最终答复仍可从快照取得
        var cursor = supplied ?? BridgeCursor(epoch: buffer.epoch, task: taskID, turn: turn, sequence: buffer.sequence)
        let expired = cursor.epoch != buffer.epoch || !(buffer.sequence - buffer.events.count ... buffer.sequence).contains(cursor.sequence)
        if expired {
            cursor = BridgeCursor(epoch: buffer.epoch, task: taskID, turn: turn, sequence: buffer.sequence)
        }
        let key = BridgeTurnKey(task: taskID, turn: turn)
        if !details.status.isTerminal, record.latestTurnID == turn, subscriptions[taskID]?.isTrackingTask != true, !deletedThreads.contains(taskID) {
            do {
                try restoreForObservation(record, clientModes: modes)
            } catch is CancellationError { throw CancellationError() } catch {}
            record = try requireTask(taskID, configurationID: configurationID)
            details = try turnDetails(for: turn, in: record)
        }
        func currentHistory() throws -> BridgeHistoryStatus {
            if let retry = replayRetry(for: record, turn: turn) {
                return .retry(at: retry)
            }
            return try recoverHistoryIfNeeded(record: record, turn: turn, state: details.status, knownEntry: details.entry)
        }
        var history = try currentHistory()
        // 即使没有新事件, 只要有当前客户端能处理的请求就立即返回
        let caughtUp = supplied != nil && !expired && cursor.sequence == buffers[turn]?.sequence && !requests.forTurn(key).contains {
            $0.isReady(state: details.status, history: history) && $0.canPresent(in: modes)
        }
        if case let .retry(at) = history, caughtUp, seconds == 0, let previous = buffer.historyRetry, previous.deadline > .now {
            throw BridgeFailure("history_retry_later", "Retry codex_wait with the same cursor after \(Self.retrySeconds(until: at)) seconds.")
        }
        let delay = switch history {
        case let .retry(at): min(seconds, Self.retrySeconds(until: at))
        case .ready where buffers[turn]?.hasDeferredQuestions == true: min(seconds, 1)
        case .ready where !details.status.isTerminal && !deletedThreads.contains(taskID): seconds
        default: 0
        }
        if caughtUp, delay > 0 {
            try await waitForTurnUpdate(task: taskID, turn: turn, seconds: delay)
            record = try requireTask(taskID, configurationID: configurationID)
            details = try turnDetails(for: turn, in: record)
            history = try currentHistory()
        }
        // 未指定轮次的首次查询可能在补读中发现新轮次, 改读最新状态, 不再额外等待
        if requestedTurn == nil, supplied == nil, observed == nil, history == .ready,
           let latest = try taskRecord(for: taskID)?.latestTurnID, latest != turn {
            return try await wait(task: taskID, turn: latest, after: nil, seconds: 0, configurationID: configurationID, modes: modes)
        }
        return snapshot(for: record, turn: turn, state: details.status, cursor: cursor, expired: expired, history: history, modes: modes)
    }

    private func replayRetry(for record: BridgeTaskRecord, turn: String) -> ContinuousClock.Instant? {
        record.latestTurnID == turn ? deferredTurnRetry(for: record.id) : nil
    }

    private static func retrySeconds(until at: ContinuousClock.Instant) -> Int {
        max(1, Int(ceil(TimeInterval(ContinuousClock.now.duration(to: at)))))
    }

    // MARK: - 事件与答复分页

    private func snapshot(
        for record: BridgeTaskRecord,
        turn: String,
        state: BridgeTurnStatus,
        cursor: BridgeCursor,
        expired: Bool,
        history: BridgeHistoryStatus,
        modes: Set<BridgeElicitationMode>
    ) -> BridgeJSON {
        let taskID = record.id
        var cursor = cursor
        let buffer = ensureBuffer(turn, task: taskID)
        var lost = expired
        if cursor.epoch != buffer.epoch {
            cursor = BridgeCursor(epoch: buffer.epoch, task: taskID, turn: turn, sequence: buffer.sequence)
            lost = true
        }
        if cursor.sequence < buffer.sequence - buffer.events.count {
            cursor.sequence = buffer.sequence - buffer.events.count
            lost = true
        }
        // 答复被替换后旧偏移已失效, 从头返回正文以免拼接两个版本
        if cursor.offset > 0, lost || cursor.resultVersion != buffer.resultVersion {
            cursor.offset = 0
            cursor.resultVersion = nil
            lost = true
        }
        // 后续事件可能已经关闭了某个提问, 等本轮回放完再返回事件和待答表单
        let replaying = replayRetry(for: record, turn: turn) != nil
        let (events, moreEvents) = replaying ? ([], false) : buffer.page(from: &cursor)
        let (result, moreText) = state == .completed && history == .ready ? buffer.result(from: &cursor) : (.null, false)
        let pending = replaying ? [] : requests.forTurn(.init(task: taskID, turn: turn))
        var fields: [String: BridgeJSON] = [
            "taskId": .string(taskID),
            "turnId": .string(turn),
            "status": .string(pending.contains(where: \.blocking) ? BridgeTurnStatus.waiting.rawValue : state.rawValue),
            "events": .array(events),
            "nextCursor": cursor.encoded,
            "hasMore": .bool(moreEvents || moreText || history == .more),
            "pendingRequests": .array(pending.map(\.info))
        ]
        if history == .ready, state.isTerminal || subscriptions[taskID]?.isTrackingTask == true {
            fields["freshness"] = "current"
        } else {
            fields["freshness"] = "reconciling"
        }
        if case let .retry(at) = history {
            fields["hasMore"] = .bool(true)
            fields["retryAfterSeconds"] = .integer(Self.retrySeconds(until: at))
        } else if history == .unavailable {
            fields["resultWarning"] = "history_unavailable"
        }
        if buffer.hasDeferredQuestions {
            fields["pendingRequestWarning"] = "question_capacity_reached"
            if history == .ready {
                fields["hasMore"] = .bool(true)
                fields["retryAfterSeconds"] = .integer(1)
            }
        }
        if lost {
            fields["warning"] = "cursor_expired"
        }
        if state == .completed {
            fields["result"] = result
            fields["resultAvailable"] = .bool(history == .ready && buffer.answer?.text != nil)
            if history == .ready, let answer = buffer.answer, answer.text == nil {
                fields["resultWarning"] = "result_too_large"
            }
        }
        if let failure = buffer.failureMessage, state == .failed {
            fields["failureMessage"] = .string(failure)
        }
        let actionable = pending.filter { $0.isReady(state: state, history: history) }
        if let first = actionable.first(where: { $0.canPresent(in: modes) }) {
            fields["nextAction"] = ["tool": "codex_respond", "arguments": ["taskId": .string(taskID), "requestId": .string(first.id)]]
        } else if let first = actionable.first {
            fields["formRequired"] = .string(first.requiredClient(canInterrupt: state.isActive))
        }
        return .object(fields)
    }
}
