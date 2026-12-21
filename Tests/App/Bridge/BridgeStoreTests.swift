import Foundation
import Testing

struct BridgeStoreTests {
    @Test func bridgeJSONPreservesBytesUsedToIdentifyRetries() throws {
        let message: BridgeJSON = ["z": "/目录/a", "a": [.bool(true), .null, .integer(-17), .number(1.25)]]
        let expected = #"{"a":[true,null,-17,1.25],"z":"/目录/a"}"#
        #expect(try message.data() == Data(expected.utf8))
        #expect(try message.jsonText() == expected)
        #expect(throws: EncodingError.self) { try BridgeJSON.number(.infinity).jsonText() }
    }

    @Test(.tags(.integration))
    func configurationPermissionsValidateOnWriteAndRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try BridgeStore(directory: directory)
        #expect(try store.db.number("PRAGMA user_version") == 1)
        let configuration = BridgeConfiguration(id: UUID(), name: "writer", permissions: .init(sandbox: .workspaceWrite, approvalsReviewer: .autoReview))
        let invalid = BridgeConfiguration(id: configuration.id, name: "invalid", permissions: .init(writableRoots: ["relative"]))
        #expect(throws: BridgeFailure.self) { try store.addConfiguration(invalid, token: "token") }
        try store.addConfiguration(configuration, token: "token")
        #expect(throws: BridgeFailure.self) { try store.updateConfiguration(invalid) }
        #expect(try store.configurations() == [configuration])

        var stored: BridgeJSON?
        try store.db.rows("SELECT permissions FROM configurations") { row in
            stored = try JSONDecoder().decode(BridgeJSON.self, from: Data(BridgeSQLite.text(row, 0).utf8))
        }
        #expect(stored == ["sandbox": "workspace-write", "network": "deny", "approval": "on-request", "approvalsReviewer": "auto-review", "writableRoots": []])
        for (key, value) in [("sandbox", "unknown"), ("network", "ask"), ("approval", "sometimes"), ("approvalsReviewer", "unknown")] {
            var fields = try #require(stored?.fields)
            fields[key] = .string(value)
            let json = try BridgeJSON.object(fields).jsonText()
            try store.db.run("UPDATE configurations SET permissions = ?", [.text(json)])
            let failure = #expect(throws: BridgeFailure.self) { try store.configurations() }
            #expect(failure?.code == "invalid_configuration")
        }
    }

    @Test(.tags(.integration))
    func retainedOperationsReplayAcrossReopenAndExpire() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try BridgeStore(directory: directory)
        let configurationID = UUID()
        let digest = BridgeStore.digest(Data("token".utf8))
        try store.addConfiguration(BridgeConfiguration(id: configurationID, name: "client", permissions: .init()), token: "token")
        let key = BridgeOperationKey(configurationID: configurationID, tool: .reply, id: "rejected")
        let failure = BridgeFailure("codex_rejected", "rejected")
        #expect(try store.reserve(key, digest: digest, task: "thread") == nil)
        try store.fail(key, error: failure)
        let reopened = try BridgeStore(directory: directory)
        let rejection = #expect(throws: BridgeFailure.self) { try reopened.replay(key, digest: digest) }
        #expect(rejection?.code == failure.code)
        #expect(rejection?.detail == failure.detail)
        let conflict = #expect(throws: BridgeFailure.self) { try reopened.replay(key, digest: Data()) }
        #expect(conflict?.code == "operation_conflict")
        try reopened.prune(now: Date().addingTimeInterval(BridgeStore.retention + 1))
        #expect(try reopened.replay(key, digest: digest) == nil)
    }

    @Test(.tags(.integration))
    func runtimePrunesDailyAndRetriesFiveSecondsAfterDatabaseContention() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let runtime = try preferences.makeBridgeRuntime(in: directory.url) { BridgeFixture() }
        let configuration = try await runtime.createConfiguration(name: "reader")
        let store = try BridgeStore(directory: directory.url)
        let now = Date()
        let expired = BridgeTaskRecord(id: "expired", configurationID: configuration.id, workspace: directory.url.path, title: "", status: .completed, updated: now.addingTimeInterval(-BridgeStore.retention - 1))
        try store.insertTask(expired)
        try await runtime.pruneIfNeeded(now: now)
        #expect(try store.task(expired.id) != nil)

        let due = now.addingTimeInterval(86400)
        try store.db.run("BEGIN IMMEDIATE")
        try await runtime.pruneIfNeeded(now: due)
        try store.db.run("COMMIT")
        try await runtime.pruneIfNeeded(now: due.addingTimeInterval(4))
        #expect(try store.task(expired.id) != nil)
        let retry = due.addingTimeInterval(5)
        try await runtime.pruneIfNeeded(now: retry)
        #expect(try store.task(expired.id) == nil)

        try store.insertTask(expired)
        try await runtime.pruneIfNeeded(now: retry.addingTimeInterval(86399))
        #expect(try store.task(expired.id) != nil)
        try await runtime.pruneIfNeeded(now: retry.addingTimeInterval(86400))
        #expect(try store.task(expired.id) == nil)
    }

    @Test(.tags(.integration))
    func receiptAndTurnCommitTogetherAndExpireIndependently() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try BridgeStore(directory: directory)
        let configurationID = UUID()
        let digest = BridgeStore.digest(Data("test".utf8))
        try store.addConfiguration(BridgeConfiguration(id: configurationID, name: "test", permissions: .init()), token: "token")
        let key = BridgeOperationKey(configurationID: configurationID, tool: .start, id: "submit")
        #expect(try store.reserve(key, digest: digest, task: nil) == nil)
        let expired = Date().addingTimeInterval(-BridgeStore.retention - 3600)
        var task = BridgeTaskRecord(id: "thread", configurationID: configurationID, workspace: "/fixture", title: "", updated: expired)
        try store.recordThread(task, for: key)
        try store.beginFirstTurn(key)
        let cursor = BridgeCursor(epoch: UUID(), task: task.id, turn: "turn", sequence: 0)
        task.updateTurn(cursor.turn, status: .completed, at: expired)
        // 只拦截回执更新, 验证失败后任务仍停在原状态, 重试也拿不到成功回执
        try store.db.run("""
        CREATE TEMP TRIGGER fail_receipt BEFORE UPDATE ON operations
        BEGIN SELECT RAISE(ABORT, 'fixture'); END
        """)
        #expect(throws: BridgeSQLite.Failure.self) { try store.complete(key, cursor: cursor, task: task) }
        #expect(try store.task(task.id)?.status == .idle)
        let unknown = #expect(throws: BridgeFailure.self) { try store.replay(key, digest: digest) }
        #expect(unknown?.code == "outcome_unknown")
        #expect(unknown?.detail == task.id)
        try store.db.run("DROP TRIGGER fail_receipt")
        try store.complete(key, cursor: cursor, task: task)
        let active = BridgeTaskRecord(
            id: "running",
            configurationID: configurationID,
            workspace: "/fixture",
            title: "",
            latestTurnID: "active-turn",
            status: .running,
            updated: expired
        )
        try store.insertTask(active)
        let expiredQuestion = try BridgeOperationKey.question(configurationID, task: task.id, origin: cursor.turn, item: "question")
        let activeQuestion = try BridgeOperationKey.question(configurationID, task: active.id, origin: "active-turn", item: "question")
        _ = try store.reserve(expiredQuestion, digest: digest, task: task.id)
        _ = try store.reserve(activeQuestion, digest: digest, task: active.id)
        try store.db.run("UPDATE operations SET created = ? WHERE status = 'pending'", [.integer(BridgeStore.milliseconds(expired))])

        #expect(try store.prune(now: Date()) == [task.id])
        #expect(try store.task(task.id) == nil)
        #expect(try !store.isPending(expiredQuestion))
        #expect(try store.isPending(activeQuestion))
        #expect(try store.replay(key, digest: digest) == .receipt(cursor.receipt))
    }

    @Test(.tags(.integration))
    func taskPaginationSurvivesReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try BridgeStore(directory: directory)
        let configurationID = UUID()
        let configuration = BridgeConfiguration(id: configurationID, name: "client", permissions: .init())
        try db.addConfiguration(configuration, token: "test")
        let timestamp = Date(timeIntervalSince1970: 12345.678)
        for index in 0 ..< 45 {
            let id = String(format: "%02d", index)
            try db.insertTask(BridgeTaskRecord(id: id, configurationID: configurationID, workspace: directory.path, title: "", latestTurnID: "current", status: .running, updated: timestamp))
        }
        let blocking: Set<BridgeTurnKey> = [.init(task: "44", turn: "previous"), .init(task: "05", turn: "current"), .init(task: "04", turn: "current")]
        let first = try db.list(configurationID: configurationID, workspace: directory.path, status: nil, after: nil, blocking: blocking)
        #expect(first.count == 41)
        #expect(first.first?.status == .running)
        #expect(first.filter { $0.status == .waiting }.map(\.id) == ["05", "04"])
        let last = first[39]
        let cursor = BridgeListCursor(configurationID: configurationID, workspace: directory.path, status: nil, updated: last.updated, id: last.id)
        let encoded = try #require(try cursor.encoded().text)
        let data = try #require(Data(base64Encoded: encoded))
        let fields = try JSONDecoder().decode(BridgeJSON.self, from: data)
        #expect(fields["owner"] == .string(configurationID.uuidString))
        #expect(fields["workspace"] == .string(directory.path))
        let reopened = try BridgeStore(directory: directory)
        let decoded = try BridgeListCursor.decode(encoded)
        let next = try reopened.list(configurationID: configurationID, workspace: decoded.workspace, status: nil, after: decoded, blocking: blocking)
        #expect(next.count == 5)
        #expect(next.first?.id == "04" && next.first?.status == .waiting)
        #expect(Set(first.prefix(40).map(\.id) + next.map(\.id)).count == 45)
        let waiting = try reopened.list(configurationID: configurationID, workspace: directory.path, status: "waiting", after: nil, blocking: blocking)
        #expect(waiting.map(\.id) == ["05", "04"])
        #expect(waiting.allSatisfy { $0.status == .waiting })
        #expect(try reopened.task("04")?.status == .running)
    }
}
