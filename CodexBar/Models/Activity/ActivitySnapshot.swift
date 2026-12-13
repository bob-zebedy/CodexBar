import Foundation

nonisolated enum ActivityRetention {
    /// 活动状态, 任务历史和子 Agent 关联共用的保留窗口
    static let window: TimeInterval = 24 * 60 * 60
    /// 已结束任务在快照和界面中的展示保留窗口
    static let terminalDisplayWindow: TimeInterval = 10 * 60
}

/// 正在运行或等待回应的任务摘要
nonisolated struct ActivityTaskSnapshot: Equatable, Identifiable {
    let id: UUID
    let projectName: String?
    let modelName: String?
    let effort: String?
    let startedAt: Date?
    let stateChangedAt: Date
    /// 缺少统计所需的活动字段时为 nil, 确认没有活跃子 Agent 时为 0
    let activeSubagentCount: Int?
    var tokenUsage: TokenUsage?
    var approvalActionText: String?
    var presentation: ActivityLiveSummary?
    let threadID: String
}

/// 轮次结束后生成的记录, 仅凭这条记录无法判断任务是否成功
nonisolated struct ActivityCompletion: Equatable, Identifiable {
    let id: UUID
    // 延续运行期间的 UI 状态, 终态记录仍使用独立的 id
    var taskID: UUID?
    let projectName: String?
    let modelName: String?
    let effort: String?
    let completedAt: Date
    let duration: TimeInterval?
    var tokenUsage: TokenUsage?
    let threadID: String
}

/// 本轮确认的终态和快照一起发布, 历史恢复只发布快照
nonisolated struct ActivityPresentationUpdate {
    let snapshot: ActivitySnapshot
    let terminalEvents: [ActivityTerminalEvent]
}

nonisolated enum ActivityTerminalEvent: Equatable {
    case completed(ActivityCompletion)
    case terminated(ActivityTermination)

    var id: UUID {
        switch self {
        case let .completed(completion): completion.id
        case let .terminated(termination): termination.id
        }
    }

    var endedAt: Date {
        switch self {
        case let .completed(completion): completion.completedAt
        case let .terminated(termination): termination.terminatedAt
        }
    }
}

/// 最近终止的任务都不触发完成提醒, 包括用户中断的任务
nonisolated struct ActivityTermination: Equatable, Identifiable {
    let id: UUID
    var taskID: UUID?
    let projectName: String?
    let modelName: String?
    let effort: String?
    let terminatedAt: Date
    let duration: TimeInterval?
    var tokenUsage: TokenUsage?
    var isFailure = false
    let threadID: String
}

/// 实时越过静默阈值时交给通知服务的最小信息, 不包含原始 thread 或 turn ID
nonisolated struct ProtectionNotice: Equatable, Sendable {
    let taskID: UUID
    let attemptID: UUID
    let projectName: String?
    let inactivityDurationText: String
}

/// UI 只读取该快照, 不直接读取或解释活动事件
nonisolated struct ActivitySnapshot: Equatable {
    /// 这里只记录等待审批的任务
    let approvalWaitingTasks: [ActivityTaskSnapshot]
    let runningTasks: [ActivityTaskSnapshot]
    let recentCompletions: [ActivityCompletion]
    let recentTerminations: [ActivityTermination]

    static let empty = ActivitySnapshot(
        approvalWaitingTasks: [],
        runningTasks: [],
        recentCompletions: [],
        recentTerminations: []
    )

    /// 面板还把等待其他交互的任务列为等待, 即使这类交互不阻塞执行
    var panelWaitingTasks: [ActivityTaskSnapshot] {
        approvalWaitingTasks + runningTasks.filter { $0.presentation?.waiting != nil }
    }

    var panelRunningTasks: [ActivityTaskSnapshot] {
        runningTasks.filter { $0.presentation?.waiting == nil }
    }

    /// 通知和防睡眠只把审批和阻塞执行的输入请求算作等待
    var blockingWaitingTaskIDs: Set<UUID> {
        Set(approvalWaitingTasks.map(\.id)).union(
            runningTasks.lazy.filter { $0.presentation?.hasBlockingInputRequest == true }.map(\.id)
        )
    }

    var keepAliveTaskIDs: (running: Set<UUID>, waiting: Set<UUID>) {
        let waiting = blockingWaitingTaskIDs
        return (Set(runningTasks.map(\.id)).subtracting(waiting), waiting)
    }

    var mostRecentCompletion: ActivityCompletion? {
        recentCompletions.first
    }

    var mostRecentTermination: ActivityTermination? {
        recentTerminations.first
    }

    var latestTerminalEvent: ActivityTerminalEvent? {
        if let termination = mostRecentTermination,
           mostRecentCompletion.map({ termination.terminatedAt >= $0.completedAt }) ?? true {
            return .terminated(termination)
        }
        return mostRecentCompletion.map(ActivityTerminalEvent.completed)
    }

    var approvalWaitingTaskCount: Int {
        approvalWaitingTasks.count
    }

    var runningCount: Int {
        runningTasks.count
    }

    var activeCount: Int {
        approvalWaitingTaskCount + runningCount
    }

    var hasActiveTasks: Bool {
        activeCount > 0
    }

    var hasActivityCenterContent: Bool {
        hasActiveTasks || !recentCompletions.isEmpty || !recentTerminations.isEmpty
    }
}

/// 等待通知使用任务实际开始等待的时间, ActivityMonitor 在初始化和恢复期间暂停通知
nonisolated enum ActivityTransition: Equatable {
    case waiting(ActivityTaskSnapshot, since: Date)
    case completed(ActivityCompletion)
}
