import Foundation

/// 活动卡片根据快照显示的任务状态
nonisolated enum ActivityCardItem: Equatable {
    case waiting(ActivityTaskSnapshot)
    case running(ActivityTaskSnapshot)
    case completed(ActivityCompletion)
    case terminated(ActivityTermination)
    case idle
}

extension ActivityCardItem {
    nonisolated var cardSelectionID: String? {
        switch self {
        case let .waiting(task), let .running(task): task.threadID
        case let .completed(task): task.threadID
        case let .terminated(task): task.threadID
        case .idle: nil
        }
    }

    nonisolated var isCardWaiting: Bool {
        if case .waiting = self {
            true
        } else {
            false
        }
    }

    nonisolated var cardEndedAt: Date? {
        switch self {
        case let .completed(task): task.completedAt
        case let .terminated(task): task.terminatedAt
        default: nil
        }
    }
}
