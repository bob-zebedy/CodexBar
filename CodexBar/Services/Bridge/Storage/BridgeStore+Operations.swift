import Foundation
import SQLite3

nonisolated struct BridgeOperationKey: Hashable {
    let configurationID: UUID
    let tool: BridgeTool
    let id: String

    static func question(_ configurationID: UUID, task: String, origin: String, item: String) throws -> Self {
        let identity: BridgeJSON = [.string(task), .string(origin), .string(item)]
        return try Self(configurationID: configurationID, tool: .reply, id: "question/" + identity.jsonText())
    }

    var bindings: [BridgeSQLite.Value] {
        [.text(configurationID.uuidString), .text(tool.rawValue), .text(id)]
    }
}

nonisolated extension BridgeStore {
    private static let operationPredicate = "configuration = ? AND tool = ? AND id = ?"
    private static let pendingClientReplies = "configuration = ? AND task = ? AND tool = 'codex_reply' AND id GLOB 'client/*' AND status = 'pending'"
    /// question/ 后的 JSON 数组依次保存任务, 原轮次和题目标识
    private static let pendingQuestionReplies = """
    configuration = ? AND task = ? AND tool = 'codex_reply' AND id GLOB 'question/*' AND status = 'pending'
    AND (json_extract(substr(operations.id, 10), '$[1]') = ? OR EXISTS (
        SELECT 1 FROM questions WHERE questions.task = operations.task AND questions.turn = ?
            AND questions.origin = json_extract(substr(operations.id, 10), '$[1]')
            AND questions.item = json_extract(substr(operations.id, 10), '$[2]')
    ))
    """

    enum SavedOperation: Equatable {
        case receipt(BridgeJSON)
        case firstTurnPending(task: String)
    }

    func replay(_ key: BridgeOperationKey, digest: Data) throws -> SavedOperation? {
        var result: SavedOperation?
        try db.rows("""
        SELECT arguments, status, task, turn, buffer, sequence, error, detail
        FROM operations WHERE \(Self.operationPredicate)
        """, key.bindings) { row in
            guard BridgeSQLite.blob(row, 0) == digest else { throw BridgeFailure("operation_conflict") }
            switch BridgeSQLite.text(row, 1) {
            case "succeeded":
                guard let epoch = UUID(uuidString: BridgeSQLite.text(row, 4)) else { throw BridgeFailure("invalid_cursor") }
                result = .receipt(BridgeCursor(epoch: epoch, task: BridgeSQLite.text(row, 2), turn: BridgeSQLite.text(row, 3), sequence: Int(sqlite3_column_int64(row, 5))).receipt)
            case "failed":
                let code = BridgeSQLite.text(row, 6)
                // 线程已创建而首轮还没发出时, 重试可以从这个线程继续
                guard code == "first_turn_not_sent" else {
                    throw BridgeFailure(code, BridgeSQLite.text(row, 7))
                }
                result = .firstTurnPending(task: BridgeSQLite.text(row, 2))
            default: throw BridgeFailure("outcome_unknown", BridgeSQLite.text(row, 2))
            }
        }
        return result
    }

    func reserve(_ key: BridgeOperationKey, digest: Data, task: String?) throws -> BridgeJSON? {
        try db.transaction {
            if let replay = try replay(key, digest: digest) {
                switch replay {
                case let .receipt(value): return value
                case let .firstTurnPending(task): throw BridgeFailure("outcome_unknown", task)
                }
            }
            guard try db.number("SELECT count(*) FROM operations") < 20000 else { throw BridgeFailure("capacity_reached") }
            if key.tool == .start, try db.number("SELECT count(*) FROM tasks") >= 2000 {
                throw BridgeFailure("capacity_reached")
            }
            try db.run(
                "INSERT INTO operations (configuration, tool, id, arguments, task, created) VALUES (?, ?, ?, ?, ?, ?)",
                key.bindings + [.blob(digest), .optional(task), .integer(Self.milliseconds(Date()))]
            )
            return nil
        }
    }

    func recordThread(_ record: BridgeTaskRecord, for key: BridgeOperationKey) throws {
        try db.transaction {
            try insertTask(record)
            try db.updateOne("UPDATE operations SET task = ?, status = 'failed', error = 'first_turn_not_sent' WHERE \(Self.operationPredicate) AND status = 'pending'", [.text(record.id)] + key.bindings)
        }
    }

    /// 发请求前先撤掉可以安全重试的标记, 否则发送后进程退出会导致首轮被重复投递
    func beginFirstTurn(_ key: BridgeOperationKey) throws {
        try db.updateOne("""
        UPDATE operations SET status = 'pending', error = NULL
        WHERE \(Self.operationPredicate) AND status = 'failed' AND error = 'first_turn_not_sent'
        """, key.bindings)
    }

    /// 回执与任务轮次在同一事务中更新, 重试读到成功回执时也能查到对应的任务状态
    func complete(_ key: BridgeOperationKey, cursor: BridgeCursor, task: BridgeTaskRecord?, beforeTurnUpdate: () throws -> Void = {}) throws {
        try db.transaction {
            try beforeTurnUpdate()
            try db.updateOne("""
            UPDATE operations SET status = 'succeeded', task = ?, turn = ?, buffer = ?, sequence = ?
            WHERE \(Self.operationPredicate) AND status = 'pending'
            """, [.text(cursor.task), .text(cursor.turn), .text(cursor.epoch.uuidString), .integer(Int64(cursor.sequence))] + key.bindings)
            if let task {
                try updateTask(task)
                try finishUnconfirmedClientReplies(for: task)
            }
        }
    }

    func hasUnconfirmedClientReply(for record: BridgeTaskRecord) throws -> Bool {
        try db.number("SELECT EXISTS (SELECT 1 FROM operations WHERE \(Self.pendingClientReplies))", [.text(record.configurationID.uuidString), .text(record.id)]) == 1
    }

    /// 其他客户端也能开启新轮次, 发现轮次变化后虽可继续读取, 原操作的结果仍为 outcome_unknown
    func finishUnconfirmedClientReplies(for record: BridgeTaskRecord) throws {
        try db.run("UPDATE operations SET status = 'failed', error = 'outcome_unknown', detail = task WHERE \(Self.pendingClientReplies)", [.text(record.configurationID.uuidString), .text(record.id)])
    }

    func hasUnconfirmedQuestionReply(for record: BridgeTaskRecord) throws -> Bool {
        guard let turn = record.latestTurnID else { return false }
        return try db.number(
            "SELECT EXISTS (SELECT 1 FROM operations WHERE \(Self.pendingQuestionReplies))",
            [.text(record.configurationID.uuidString), .text(record.id), .text(turn), .text(turn)]
        ) == 1
    }

    func finishUnconfirmedQuestionReplies(for record: BridgeTaskRecord, turn: String) throws {
        try db.run(
            "UPDATE operations SET status = 'failed', error = 'outcome_unknown', detail = task WHERE \(Self.pendingQuestionReplies)",
            [.text(record.configurationID.uuidString), .text(record.id), .text(turn), .text(turn)]
        )
    }

    func isPending(_ key: BridgeOperationKey) throws -> Bool {
        try db.number("SELECT EXISTS (SELECT 1 FROM operations WHERE \(Self.operationPredicate) AND status = 'pending')", key.bindings) == 1
    }

    func hasPendingReply(_ key: BridgeOperationKey, message: String) throws -> Bool {
        try db.number(
            "SELECT EXISTS (SELECT 1 FROM operations WHERE \(Self.operationPredicate) AND status = 'pending' AND arguments = ?)",
            key.bindings + [.blob(Self.digest(Data(message.utf8)))]
        ) == 1
    }

    func release(_ key: BridgeOperationKey) throws {
        try db.run("DELETE FROM operations WHERE \(Self.operationPredicate) AND status = 'pending'", key.bindings)
    }

    func fail(_ key: BridgeOperationKey, error: BridgeFailure) throws {
        try db.updateOne(
            "UPDATE operations SET status = 'failed', error = ?, detail = ? WHERE \(Self.operationPredicate) AND status = 'pending'",
            [.text(error.code), .optional(error.detail.isEmpty ? nil : error.detail)] + key.bindings
        )
    }
}
