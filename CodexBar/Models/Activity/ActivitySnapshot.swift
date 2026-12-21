import Foundation

nonisolated enum ActivityRetention {
    /// 活动状态, 任务历史和子 Agent 关联共用的保留窗口
    static let window: TimeInterval = 24 * 60 * 60
    /// 已结束任务在快照和界面中的展示保留窗口
    static let terminalDisplayWindow: TimeInterval = 10 * 60
}

/// 运行和等待共用同一份任务摘要, 开始时间缺失时保留未知耗时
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
    // 卡片用 taskID 延续运行时的交互状态, 用 id 区分每条结束记录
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
    /// 这里只收录等待审批的任务, 等待输入的任务仍保留在 runningTasks 中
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

    /// 面板把所有待回应的任务归到等待区, 包括仍能继续执行的异步提问
    var panelWaitingTasks: [ActivityTaskSnapshot] {
        approvalWaitingTasks + runningTasks.filter { $0.presentation?.waiting != nil }
    }

    var panelRunningTasks: [ActivityTaskSnapshot] {
        runningTasks.filter { $0.presentation?.waiting == nil }
    }

    /// 通知和防睡眠只看会阻塞执行的等待, 异步提问期间仍按运行中处理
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
