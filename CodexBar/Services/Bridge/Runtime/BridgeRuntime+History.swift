import Foundation

/// 表单可跨轮次保留, 补读时要把后续回复与原轮次的题目对应起来
nonisolated struct BridgeHistoryScan {
    var turns: [String]
    var cursor: String?
    var pageSize = 8
    var checkpoint: String?
    var interval = 1
    var distance = 0
    var answer: BridgeTurnEvents.CapturedAnswer?
    let answerRevision: Int
    var successor: BridgeJSON?
    var hasSuccessorHistory = false
    var confirmed: (item: String, key: BridgeOperationKey)?
    var answered: [String: Set<Int>] = [:]

    mutating func advance(to next: String?) throws {
        guard let next else {
            turns.removeLast()
            cursor = nil
            checkpoint = nil
            interval = 1
            distance = 0
            return
        }
        guard next != cursor, next != checkpoint else { throw BridgeFailure("invalid_history_cursor") }
        distance += 1
        if distance == interval {
            // 检查点的间隔每次翻倍, 只需保留一个旧游标就能识别跨页循环
            checkpoint = next
            distance = 0
            interval *= 2
        }
        cursor = next
    }
}

nonisolated enum BridgeHistoryStatus: Equatable {
    case ready, more, retry(at: ContinuousClock.Instant), unavailable
}

nonisolated struct BridgeHistoryRetry {
    private static let limit = 3
    private let attempt: Int
    let deadline: ContinuousClock.Instant

    init(after previous: Self?) {
        attempt = (previous?.attempt ?? 0) % Self.limit + 1
        deadline = .now + .seconds(1 << (attempt - 1))
    }

    var status: BridgeHistoryStatus {
        attempt == Self.limit ? .unavailable : .retry(at: deadline)
    }
}

extension BridgeRuntime {
    func recoverHistoryIfNeeded(
        record: BridgeTaskRecord,
        turn: String,
        state: BridgeTurnStatus,
        knownEntry: BridgeJSON?
    ) throws -> BridgeHistoryStatus {
        var buffer = ensureBuffer(turn, task: record.id)
        if deletedThreads.contains(record.id) {
            if state == .completed, buffer.answer == nil, !buffer.terminalHistoryRead {
                return .unavailable
            }
            if state == .failed, buffer.failureMessage == nil, !buffer.terminalHistoryRead {
                return .unavailable
            }
            return .ready
        }
        if buffer.hasDeferredQuestions, requests.hasQuestionCapacity {
            buffer.hasDeferredQuestions = false
            buffer.historyScan = nil
            buffer.needsHistory = true
            buffers[turn] = buffer
        }
        if let retry = buffer.historyRetry, retry.deadline > .now {
            return retry.status
        }
        do {
            if buffer.historyUnavailable {
                return .unavailable
            }
            let history = try readHistory(record: record, turn: turn, state: state, knownEntry: knownEntry, buffer: buffer)
            buffers[turn]?.historyRetry = nil
            return history
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as BridgeFailure where failure.code != "bridge_reconnecting" {
            // 重连无法修复循环游标或单条过大的记录, 停止对这份历史的自动重试
            if ["invalid_history_cursor", "history_item_too_large"].contains(failure.code) {
                buffers[turn]?.historyUnavailable = true
                buffers[turn]?.historyScan = nil
            }
            return .unavailable
        } catch {
            let retry = BridgeHistoryRetry(after: buffer.historyRetry)
            buffers[turn]?.historyRetry = retry
            return retry.status
        }
    }

    func ensureQuestionsRecovered(_ record: BridgeTaskRecord, turn: String) throws {
        let history = try recoverHistoryIfNeeded(record: record, turn: turn, state: record.status, knownEntry: nil)
        guard history == .ready else { throw BridgeFailure("history_reconciling", "Continue codex_wait before submitting this form.") }
    }

    // MARK: - 历史分页与答复核对

    private func readHistory(
        record: BridgeTaskRecord,
        turn: String,
        state: BridgeTurnStatus,
        knownEntry: BridgeJSON?,
        buffer: BridgeTurnEvents
    ) throws -> BridgeHistoryStatus {
        if state == .failed {
            if buffer.failureMessage == nil, !buffer.terminalHistoryRead {
                guard let entry = try knownEntry ?? readTurn(in: record.id, .matching(turn)) else { return .unavailable }
                buffers[turn]?.failureMessage = entry["error"]["message"].text.map { String($0.prefix(1024)) }
                buffers[turn]?.terminalHistoryRead = true
            }
            return .ready
        }
        let pending = requests.forTurn(.init(task: record.id, turn: turn))
        let unconfirmed = pending.contains(where: \.submissionUncertain)
        let completedForms = state == .completed && !buffer.terminalHistoryRead && pending.contains(where: \.isMessageQuestion)
        let questions = record.latestTurnID == turn && (state.isActive || state == .completed) && (buffer.needsHistory || unconfirmed || completedForms)
        let result = state == .completed && !buffer.terminalHistoryRead && (buffer.answer?.isExplicit != true || buffer.needsHistory)
        guard questions || result || buffer.historyScan != nil else { return .ready }
        let budget = Self.historyReadBudget
        return try AppServerRequestBudget.$current.withValue(budget) {
            let saved = questions ? try store.questionState(task: record.id, turn: turn) : nil
            var scan = try buffer.historyScan ?? beginHistoryScan(record: record, turn: turn, originByItem: saved?.originByItem, state: state)
            var reader: (any BridgeUpstream)?
            defer { reader?.closeImmediately() }
            // 每页读完都保存游标, 一次只读有限页, 让其他工具调用有机会继续执行
            for _ in 0 ..< 16 {
                guard let origin = scan.turns.last else { break }
                let page = try historyPage(task: record.id, turn: turn, origin: origin, scan: &scan, reader: &reader, budget: budget)
                for entry in page["data"].elements where entry["turnId"].text == origin {
                    let item = entry["item"]
                    if origin == turn, let answer = BridgeTurnEvents.preferredAnswer(from: item, over: scan.answer, newestFirst: true) {
                        scan.answer = answer
                    }
                    guard let saved else { continue }
                    try recoverQuestion(item, in: origin, for: record, turn: turn, saved: saved, scan: &scan)
                }
                // 只补正文时遇到 final_answer 即可停下, 核对提问还要继续查找答复
                if !questions, scan.answer?.isExplicit == true {
                    scan.turns.removeAll()
                    break
                }
                try scan.advance(to: page["nextCursor"].text)
                buffers[turn]?.historyScan = scan
            }
            reader?.close(waitForPeer: false)
            guard scan.turns.isEmpty else { return .more }
            try reconcileQuestionReply(scan, record: record, turn: turn)
            buffers[turn]?.finishHistoryAnswer(scan.answer, since: scan.answerRevision)
            buffers[turn]?.historyScan = nil
            buffers[turn]?.needsHistory = record.latestTurnID != turn || (scan.successor != nil && scan.confirmed == nil)
            if state == .completed {
                buffers[turn]?.terminalHistoryRead = true
            }
            return .ready
        }
    }

    private func reconcileQuestionReply(_ scan: BridgeHistoryScan, record: BridgeTaskRecord, turn: String) throws {
        guard let successor = scan.successor, let next = successor["id"].text, try taskRecord(for: record.id)?.latestTurnID == turn else { return }
        let status = BridgeTurnStatus(upstream: successor["status"])
        guard let confirmed = scan.confirmed else {
            // 下一轮的历史可能还没写入, 等轮次结束且有记录后才能排除这次提交
            if status.isTerminal, scan.hasSuccessorHistory {
                try setStatus(status, taskID: record.id, turnID: next) {
                    try store.finishUnconfirmedQuestionReplies(for: record, turn: turn)
                }
            }
            return
        }
        guard try store.isPending(confirmed.key) else { return }
        var updated = record
        updated.updateTurn(next, status: status)
        let cursor = BridgeCursor(epoch: ensureBuffer(next, task: record.id).epoch, task: record.id, turn: next, sequence: 0)
        try commitInput(confirmed.key, cursor: cursor, updatedTask: updated, previous: turn, answered: confirmed.item)
        if let request = requests.question(task: record.id, item: confirmed.item) {
            requests.close(request.id)
        }
    }

    private func historyPage(
        task: String,
        turn: String,
        origin: String,
        scan: inout BridgeHistoryScan,
        reader: inout (any BridgeUpstream)?,
        budget: AppServerRequestBudget
    ) throws -> BridgeJSON {
        var params: [String: BridgeJSON] = ["threadId": .string(task), "turnId": .string(origin), "sortDirection": "desc"]
        if let cursor = scan.cursor {
            params["cursor"] = .string(cursor)
        }
        let initialSize = scan.pageSize
        defer {
            if scan.pageSize != initialSize {
                buffers[turn]?.historyScan = scan
            }
        }
        do {
            return try budget.readPage(limit: &scan.pageSize) {
                reader?.closeImmediately()
                reader = nil
            } read: { limit in
                params["limit"] = .integer(limit)
                let connection = try reader ?? connect(.history)
                reader = connection
                return try connection.call("thread/items/list", params)
            }
        } catch AppServerError.messageTooLarge {
            throw BridgeFailure("history_item_too_large")
        } catch let AppServerError.serverError(error) {
            throw BridgeFailure("codex_rejected", error.message)
        }
    }

    private func beginHistoryScan(
        record: BridgeTaskRecord,
        turn: String,
        originByItem: [String: String]?,
        state: BridgeTurnStatus
    ) throws -> BridgeHistoryScan {
        var turns = originByItem.map { Set($0.values).subtracting([turn]).sorted() } ?? []
        turns.append(turn)
        // 表单答复可能开启新轮次, 在紧接的下一轮按题目标识和回复摘要核对提交
        var successor: BridgeJSON?
        if originByItem != nil, state == .completed, try store.hasUnconfirmedQuestionReply(for: record),
           let entry = try readTurn(in: record.id, .following(turn)), let latest = entry["id"].text {
            successor = entry
            turns.append(latest)
        }
        return BridgeHistoryScan(turns: turns, answerRevision: buffers[turn]?.answerRevision ?? 0, successor: successor)
    }

    private func recoverQuestion(
        _ item: BridgeJSON, in origin: String, for record: BridgeTaskRecord, turn: String,
        saved: (closed: Set<String>, originByItem: [String: String]), scan: inout BridgeHistoryScan
    ) throws {
        let replies = BridgeAsyncQuestions.replyIndices(in: item)
        if origin == scan.successor?["id"].text {
            scan.hasSuccessorHistory = true
            for itemID in replies.keys {
                let source = saved.originByItem[itemID] ?? turn
                let key = try BridgeOperationKey.question(record.configurationID, task: record.id, origin: source, item: itemID)
                for part in item["content"].elements {
                    if let text = part["text"].text, try store.hasPendingReply(key, message: text) {
                        scan.confirmed = (itemID, key)
                    }
                }
            }
            return
        }
        for (itemID, indices) in replies {
            scan.answered[itemID, default: []].formUnion(indices)
            if scan.confirmed?.item != itemID, let request = requests.question(task: record.id, item: itemID), request.turn == turn,
               case let .message(group, questionOrigin) = request.source, origin == turn || questionOrigin == origin {
                let answered = requests.includeAnswers(indices, for: request.id)
                try receiveQuestions(group, record: record, turn: turn, origin: questionOrigin, answered: answered)
            }
        }
        guard let group = BridgeAsyncQuestions(item), !saved.closed.contains(group.itemID),
              origin == turn || saved.originByItem[group.itemID] == origin else { return }
        let answered = (scan.answered[group.itemID] ?? []).union(buffers[turn]?.liveReplies[group.itemID] ?? [])
        if scan.confirmed?.item == group.itemID {
            return
        }
        let combined = requests.question(task: record.id, item: group.itemID).map { requests.includeAnswers(answered, for: $0.id) } ?? answered
        try receiveQuestions(group, record: record, turn: turn, origin: origin, answered: combined)
    }
}
