import CryptoKit
import Foundation

nonisolated struct ActivityTaskKey: Hashable {
    let threadID: String
    let turnID: String

    init(thread: String, turn: String) {
        threadID = thread
        turnID = turn
    }

    init?(event: ActivityDataRecord) {
        guard let threadID = event.threadID, !threadID.isEmpty,
              let turnID = event.turnID, !turnID.isEmpty else { return nil }
        self.init(thread: threadID, turn: turnID)
    }

    var protectionIdentifier: String {
        let value = "turn\u{0}\(threadID)\u{0}\(turnID)"
        // 保护标识会写入磁盘, 重命名类型时也要保留原有的哈希前缀
        let data = Data("CodexBar.ActivityProtection.v1\u{0}\(value)".utf8)
        return SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

nonisolated enum ActivityEventSource {
    case bootstrap
    case live
}

nonisolated enum ProtectionClearReason {
    case progress
    case thresholdChange
    case terminal
}

struct ProtectionCandidate {
    let key: ActivityTaskKey
    let taskID: UUID
    let projectName: String?
    let lastProgressAt: Date
    let progressGeneration: UInt64
    let inactivityDuration: ProtectionSettings.InactivityDuration
}

struct ProtectionAttempt {
    let id: UUID
    let candidate: ProtectionCandidate
    let markedAt: Date
    let timeoutTask: Task<Void, Never>
}

nonisolated enum ActivityTaskState: Equatable {
    case running
    case waitingForApproval
}

nonisolated struct PendingTerminalTask {
    var task: ActivityTask
    let supersededAt: Date
    var expiresAt: Date {
        supersededAt.addingTimeInterval(ActivityRetention.window)
    }
}

nonisolated struct ActivityTask {
    let displayID: UUID
    let key: ActivityTaskKey
    var lifecycleCoverageCheckedAt: Date?
    var terminalFailed = false
    var state: ActivityTaskState
    var projectName: String?
    var modelName: String?
    var effort: String?
    var startedAt: Date?
    var stateChangedAt: Date
    var lastProgressAt: Date
    var progressGeneration: UInt64
    var executions: [ActivityExecutionKey: ActivityExecution] = [:]
    var subagentsByThreadID: [String: SubagentObservation]
    var hasCompleteSubagentCoverage = false
    var tokenUsage: TokenUsage?

    init(
        displayID: UUID,
        key: ActivityTaskKey,
        event: ActivityDataRecord,
        state: ActivityTaskState,
        startedAt: Date?,
        progressGeneration: UInt64
    ) {
        self.displayID = displayID
        self.key = key
        self.state = state
        projectName = event.projectDisplayName
        modelName = event.model
        effort = Self.normalizedEffort(event.effort)
        self.startedAt = startedAt
        stateChangedAt = event.timestamp
        lastProgressAt = event.timestamp
        self.progressGeneration = progressGeneration
        subagentsByThreadID = [:]
        recordExecutionEvent(event)
    }

    /// 起点可信时返回到 end 的精确耗时, 起点缺失或晚于 end 时为 nil
    func preciseDuration(until end: Date) -> TimeInterval? {
        guard let startedAt, end >= startedAt else {
            return nil
        }
        return end.timeIntervalSince(startedAt)
    }

    var snapshot: ActivityTaskSnapshot {
        ActivityTaskSnapshot(
            id: displayID,
            projectName: projectName,
            modelName: modelName,
            effort: effort,
            startedAt: startedAt,
            stateChangedAt: stateChangedAt,
            activeSubagentCount: activeSubagentCount,
            tokenUsage: tokenUsage,
            approvalActionText: displayedApproval?.actionText,
            presentation: livePresentation,
            threadID: key.threadID
        )
    }

    private var livePresentation: ActivityLiveSummary? {
        let live = executions.filter { !$0.value.isTerminal && !$0.value.isDetached }.compactMap { key, value in
            value.presentation.map { (key, $0.summary) }
        }
        guard !live.isEmpty else { return nil }
        let waiting = live.filter { $0.1.waiting != nil }.min { ($0.1.waiting?.since ?? .distantFuture) < ($1.1.waiting?.since ?? .distantFuture) }
        let root = live.first { $0.0.agentThreadID == nil }
        var result = (waiting ?? root ?? live.max { $0.1.updatedAt < $1.1.updatedAt })!.1
        result.recent = live.compactMap(\.1.recent).max { $0.at < $1.at }
        result.toolCount = live.allSatisfy { $0.1.toolCount != nil } ? live.reduce(0) { $0 + ($1.1.toolCount ?? 0) } : nil
        result.blockingInputSince = live.compactMap(\.1.blockingInputSince).min()
        return result
    }

    var blockingWaitStartedAt: Date? {
        [state == .waitingForApproval ? stateChangedAt : nil, livePresentation?.blockingInputSince]
            .compactMap(\.self).min()
    }

    var turnReference: ActivityTurnReference {
        ActivityTurnReference(
            threadID: key.threadID,
            turnID: key.turnID
        )
    }

    var lastActivityAt: Date {
        lastProgressAt
    }

    // MARK: - 生命周期核查与任务进展

    func hasFreshLifecycle(at now: Date) -> Bool {
        lifecycleCoverageCheckedAt.map { now.timeIntervalSince($0) < 5 } == true
    }

    mutating func recordLifecycleRead(_ state: TurnLifecycleState, at now: Date) {
        lifecycleCoverageCheckedAt = state.readStatus == .complete ? (state.verifiedAt ?? now) : nil
    }

    /// 调整阈值后仍从最后一次进展计时, 恢复展示时允许沿用这个时间
    var protectionReferenceAt: Date {
        lastProgressAt
    }

    /// 只有最近一次生命周期读取完整且仍有效时, 才能因静默超时隐藏任务
    func protectionDeadline(at now: Date, inactivityDuration: TimeInterval) -> Date? {
        guard hasFreshLifecycle(at: now) else { return nil }
        return protectionReferenceAt.addingTimeInterval(inactivityDuration)
    }

    mutating func mergeMetadata(from event: ActivityDataRecord) {
        if event.agentThreadID == nil {
            projectName = event.projectDisplayName ?? projectName
            modelName = event.model ?? modelName
        }
        mergeEffort(event.effort)
    }

    @discardableResult
    mutating func recordProgress(at timestamp: Date) -> Bool {
        guard timestamp > lastProgressAt else { return false }
        lastProgressAt = timestamp
        progressGeneration &+= 1
        return true
    }

    mutating func mergeEffort(_ incomingEffort: String?) {
        guard let incomingEffort = Self.normalizedEffort(incomingEffort) else {
            return
        }
        guard let effort else {
            effort = incomingEffort
            return
        }
        guard effort != incomingEffort, effort != "mixed" else {
            return
        }
        self.effort = "mixed"
    }

    mutating func recordSubagentActivity(
        agentThreadID: String?,
        isStarting: Bool,
        hasEnded: Bool = false,
        at timestamp: Date
    ) {
        guard let agentThreadID else {
            hasCompleteSubagentCoverage = false
            return
        }

        let previous = subagentsByThreadID[agentThreadID]
        if let previous, timestamp < previous.timestamp {
            return
        }
        if !isStarting, previous == nil {
            hasCompleteSubagentCoverage = false
        }
        subagentsByThreadID[agentThreadID] = SubagentObservation(
            isRunning: isStarting && !hasEnded,
            timestamp: timestamp
        )
    }

    private var activeSubagentCount: Int? {
        guard hasCompleteSubagentCoverage else {
            return nil
        }
        return subagentsByThreadID.values.reduce(into: 0) { count, observation in
            if observation.isRunning {
                count += 1
            }
        }
    }

    private static func normalizedEffort(_ effort: String?) -> String? {
        guard let effort else {
            return nil
        }
        let value = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    // MARK: - 执行记录与审批状态

    var displayedApproval: ActivityApproval? {
        executions.values.compactMap(\.approval).min {
            if $0.requestedAt != $1.requestedAt {
                return $0.requestedAt < $1.requestedAt
            }
            return $0.sequence < $1.sequence
        }
    }

    func executionKey(for event: ActivityDataRecord) -> ActivityExecutionKey {
        // 子任务缺少 Agent 标识时单独记录, 避免把它的进展和审批归给主轮次
        ActivityExecutionKey(
            agentThreadID: event.agentThreadID,
            turnID: event.turnID,
            isUnattributed: event.agentThreadID == nil && event.origin != .main
        )
    }

    var lastMainEventAt: Date {
        executions.filter { $0.key.agentThreadID == nil && !$0.key.isUnattributed }
            .values.map(\.lastEventAt).max() ?? startedAt ?? .distantPast
    }

    func acceptsExecutionEvent(_ event: ActivityDataRecord) -> Bool {
        let execution = executions[executionKey(for: event)]
        return execution?.isTerminal != true && execution?.isDetached != true && event.timestamp >= (execution?.lastEventAt ?? .distantPast)
    }

    mutating func recordExecutionEvent(_ event: ActivityDataRecord) {
        let owner = executionKey(for: event)
        var execution = executions[owner] ?? ActivityExecution()
        execution.lastEventAt = max(execution.lastEventAt, event.timestamp)
        executions[owner] = execution
    }

    mutating func resumeExecution(from event: ActivityDataRecord) {
        recordExecutionEvent(event)
        refreshApprovalState(at: event.timestamp, restoresRunning: true)
    }

    mutating func recordApprovalRequest(from event: ActivityDataRecord) -> Bool {
        let wasWaiting = state == .waitingForApproval
        let owner = executionKey(for: event)
        recordExecutionEvent(event)
        if executions[owner]?.approval == nil {
            executions[owner]?.approval = ActivityApproval(
                requestedAt: event.timestamp, toolName: event.toolName, sequence: progressGeneration,
                itemType: event.context?.itemType, commandActionTypes: event.commandActionTypes
            )
        }
        refreshApprovalState(at: event.timestamp)
        return !wasWaiting && state == .waitingForApproval
    }

    mutating func mergeExecutionLifecycle(_ lifecycle: TurnLifecycleState, owner: ActivityExecutionKey) {
        // 执行项脱离跟踪后不再显示审批或进度, 仍要保留身份以便后续核对
        if lifecycle.tracking != .live {
            var execution = executions[owner] ?? ActivityExecution()
            execution.isDetached = true
            execution.approval = nil
            execution.presentation = nil
            executions[owner] = execution
            refreshApprovalState(at: lastProgressAt)
            return
        }
        guard lifecycle.readStatus == .complete else { return }
        var execution = executions[owner] ?? ActivityExecution()
        execution.isDetached = false
        execution.presentation = lifecycle.presentation
        executions[owner] = execution
        if lifecycle.terminal != nil {
            finishExecution(owner, at: lifecycle.lastProgressAt ?? lastProgressAt)
        } else if let waiting = lifecycle.isWaitingForApproval, let changedAt = lifecycle.approvalChangedAt {
            var execution = executions[owner] ?? ActivityExecution()
            if waiting {
                // 优先显示等待最久的请求, 缺少请求明细时用审批状态变化的时间作为起点
                let approval = lifecycle.pendingApprovals.min {
                    if $0.value.requestedAt != $1.value.requestedAt {
                        return $0.value.requestedAt < $1.value.requestedAt
                    }
                    return $0.key < $1.key
                }?.value ?? ActivityApproval(
                    requestedAt: changedAt, toolName: nil, sequence: progressGeneration
                )
                execution.approval = approval
            } else {
                execution.approval = nil
            }
            executions[owner] = execution
            refreshApprovalState(at: changedAt)
        }
    }

    mutating func finishExecution(_ owner: ActivityExecutionKey, at timestamp: Date) {
        var execution = executions[owner] ?? ActivityExecution()
        execution.approval = nil
        execution.isTerminal = true
        execution.presentation = nil
        executions[owner] = execution
        refreshApprovalState(at: timestamp)
    }

    private mutating func refreshApprovalState(at timestamp: Date, restoresRunning: Bool = false) {
        if let approval = displayedApproval {
            if state != .waitingForApproval {
                state = .waitingForApproval
                stateChangedAt = approval.requestedAt
            }
        } else if state == .waitingForApproval || restoresRunning, state != .running {
            state = .running
            stateChangedAt = timestamp
        }
    }
}

nonisolated struct ActivityExecutionKey: Hashable {
    let agentThreadID: String?
    let turnID: String?
    var isUnattributed = false
}

nonisolated struct ActivityApproval {
    let requestedAt: Date
    let toolName: String?
    let sequence: UInt64
    var itemType: String?
    var commandActionTypes: [String]?

    var actionText: String? {
        ActivityDisplayFormat.toolActionText(itemType: itemType, toolName: toolName, commandActionTypes: commandActionTypes)
    }
}

nonisolated struct ActivityExecution {
    var lastEventAt: Date = .distantPast
    var approval: ActivityApproval?
    var isTerminal = false
    var isDetached = false
    var presentation: ActivityLivePresentation?
}

nonisolated struct SubagentObservation {
    let isRunning: Bool
    let timestamp: Date
}
