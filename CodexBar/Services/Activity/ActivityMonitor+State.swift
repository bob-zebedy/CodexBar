import Foundation

extension ActivityMonitor {
    func resetTerminalPresentationCutoff() {
        terminalPresentationNotBefore = Date()
    }

    func clearCollectedActivityState() {
        resetTerminalPresentationCutoff()
        cancelAllProtectionAttempts()
        // 被新轮次替代的任务可能还在等终态, 清空任务图前也要撤回它们的保护提醒
        let taskIDs = Set(tasks.values.map(\.displayID)).union(pendingTerminalTasks.values.map(\.task.displayID))
        for taskID in taskIDs {
            invalidateProtectionNotification(for: taskID)
        }
        suppressedTasks.removeAll()
        graph = ActivityTaskGraph()
    }
}
