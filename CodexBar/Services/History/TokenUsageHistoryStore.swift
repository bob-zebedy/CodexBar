import Foundation
import os

/// 原始观测与派生 Token 状态分别提交, 采集租约独立于数据库写锁
final nonisolated class TokenUsageHistoryStore: Sendable {
    private let directoryURL: URL
    private let database: HistoryDatabaseStore
    private let recordingLease = OSAllocatedUnfairLock<Int32?>(initialState: nil)

    init(directoryURL: URL = AppStoragePaths.directoryURL()) {
        self.directoryURL = directoryURL
        database = HistoryDatabaseStore.shared(in: directoryURL)
    }

    deinit {
        recordingLease.withLock {
            if let lease = $0 {
                JSONFileStorage.releaseLock(lease)
            }
        }
    }

    /// 慢速聚合不应延迟连接启动和退出, 采集租约单独申请和释放
    func acquireRecordingLease() throws -> Bool {
        try recordingLease.withLock { lease in
            if lease != nil {
                return true
            }
            lease = try JSONFileStorage.acquireLock(at: AppStoragePaths(rootURL: directoryURL).lockURL(.tokenUsageRecording), nonblocking: true)
            return lease != nil
        }
    }

    func releaseRecordingLease() {
        recordingLease.withLock { lease in
            if let lease {
                JSONFileStorage.releaseLock(lease)
            }
            lease = nil
        }
    }

    func appendObservation(_ observation: TokenUsageObservation, now: Date = Date()) async throws {
        _ = try await database.access { try $0.append(HistoryEventRecord(tokenUsage: observation, recordedAt: now)) }
    }

    func record(_ sample: TokenUsageSample) async throws -> TokenUsageThreadSnapshot {
        try await database.access {
            try $0.appendTokenUsage(sample)
            return try $0.tokenUsageSnapshot(threadID: sample.threadID)
        }
    }

    func snapshot(threadID: String) async throws -> TokenUsageThreadSnapshot {
        try await database.access { try $0.tokenUsageSnapshot(threadID: threadID) }
    }

    func refreshPendingDates() async throws {
        let dates = try await database.access { try $0.pendingTokenUsageDates() }
        for date in dates {
            do {
                _ = try await database.access { try $0.aggregateTokenUsage(date: date) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 单日失败保留上次提交结果, 其他日期继续处理
            }
        }
    }

    func refreshSnapshot(now: Date = Date()) async throws -> TokenUsageHistorySnapshot {
        try await refreshPendingDates()
        return try await database.access { database in
            // 聚合期间可能收到新观测, 在同一次查询中读取日总量和待处理日期
            var aggregates: [TokenUsageAggregate] = []
            let pending = try database.pendingTokenUsageDates { aggregates.append($0) }
            return TokenUsageHistorySnapshot(
                aggregates: Self.retained(aggregates, now: now),
                coverage: pending.isEmpty ? .complete : .partial(Set(pending))
            )
        }
    }

    func persistedAggregates(now: Date = Date()) async throws -> [TokenUsageAggregate] {
        try await database.access { try Self.retained($0.tokenUsageAggregates(), now: now) }
    }

    func rebuild(for dateKeys: [String]) async throws -> TokenUsageRebuildResult {
        let dates = try await database.access { try $0.tokenUsageDates(in: dateKeys) }
        var result = TokenUsageRebuildResult.empty
        for date in dates {
            do {
                let aggregate = try await database.access { try $0.aggregateTokenUsage(date: date, rebuilding: true) }
                result.dateKeys.append(date)
                result.eventCount += aggregate.eventCount
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result.failedDateKeys.append(date)
            }
        }
        return result
    }

    private static func retained(_ aggregates: [TokenUsageAggregate], now: Date) -> [TokenUsageAggregate] {
        let cutoff = HistoryStorage.dateKey(for: HistoryStorage.retentionCutoffDate(today: now))
        return aggregates.filter { $0.date >= cutoff }
    }
}

nonisolated struct TokenUsageHistorySnapshot {
    static let empty = Self(aggregates: [], coverage: .complete)

    let aggregates: [TokenUsageAggregate]
    let coverage: TokenUsageReplayCoverage

    /// 本地可展示上次计算的结果, 上传只取已处理完全部观测的日期
    var uploadableAggregates: [TokenUsageAggregate] {
        aggregates.filter { coverage.isComplete(for: $0.date) }
    }
}

nonisolated enum TokenUsageReplayCoverage: Equatable {
    case complete
    case partial(Set<String>)
    case unavailable

    func isComplete(for date: String) -> Bool {
        switch self {
        case .complete: true
        case let .partial(pending): !pending.contains(date)
        case .unavailable: false
        }
    }
}

nonisolated struct TokenUsageRebuildResult {
    var dateKeys: [String] = []
    var eventCount = 0
    var failedDateKeys: [String] = []
    static let empty = Self()
}

/// 调用方持有文件锁, 每次核对磁盘字节后复用解码结果, 不依赖 mtime 判断跨进程修改
nonisolated struct TokenUsageFileCache<Value: Codable & Equatable> {
    let url: URL
    private var data: Data?
    private var value: Value?

    init(url: URL) {
        self.url = url
    }

    mutating func load() throws -> Value? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            data = nil
            value = nil
            return nil
        }
        let current = try Data(contentsOf: url)
        if current == data {
            return value
        }
        let decoded = try StorageJSON.decoder.decode(Value.self, from: current)
        data = current
        value = decoded
        return decoded
    }

    mutating func save(_ updated: Value) throws {
        let current = try? Data(contentsOf: url)
        if let current, current == data, updated == value {
            return
        }
        let encoded = try StorageJSON.stableEncoder.encode(updated)
        if current != encoded {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoded.write(to: url, options: .atomic)
        }
        data = encoded
        value = updated
    }
}
