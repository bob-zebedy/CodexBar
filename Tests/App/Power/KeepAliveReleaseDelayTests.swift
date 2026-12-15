import Foundation
import SwiftUI
import Testing

@MainActor
struct KeepAliveReleaseDelayTests {
    @Test func delayDefaultsToImmediateAndPersistsInSeconds() throws {
        let preferences = try TestPreferences()
        let directory = try TestDirectory()
        defer {
            preferences.remove()
            try? directory.remove()
        }
        let settings = ProtectionSettings(defaults: preferences.defaults)
        let monitor = ActivityMonitor(
            protectionSettings: settings,
            protectionStore: ProtectionStore(directoryURL: directory.url),
            activityDataDirectoryURL: directory.url
        )
        func controller() -> KeepAliveController {
            KeepAliveController(activityMonitor: monitor, defaults: preferences.defaults)
        }
        #expect(controller().releaseDelay == .immediate)
        preferences.defaults.set(-1, forKey: "KeepAlive.releaseDelaySeconds")
        let current = controller()
        #expect(current.releaseDelay == .immediate)
        #expect(KeepAliveController.ReleaseDelay.allCases.map(\.rawValue) == [0, 30, 60, 180, 300, 600, 900, 1800])
        current.setReleaseDelay(.fiveMinutes)
        #expect(preferences.defaults.integer(forKey: "KeepAlive.releaseDelaySeconds") == 300)
        #expect(controller().releaseDelay == .fiveMinutes)
        current.setReleaseDelay(.immediate)
        #expect(controller().releaseDelay == .immediate)

        let host = NSHostingView(rootView: KeepAliveOptionsView(keepAliveController: current, protectionSettings: settings))
        #expect(host.fittingSize.height == SettingsOptionsPanelMetrics.height(rowCount: 6))
        #expect(host.fittingSize.width <= SettingsOptionsPanelMetrics.maximumWidth)
    }

    @Test(arguments: [ActivityDataEventKind.turnCompleted, .turnAborted])
    func onlyLastTaskEndingStartsDelayAndNewWorkCancelsIt(terminal: ActivityDataEventKind) {
        let state = KeepAliveTaskState()
        defer { state.reset() }
        var graph = ActivityTaskGraph()
        func apply(_ event: ActivityDataRecord) {
            _ = graph.consume([event], source: .live)
            let snapshot = ActivitySnapshot(
                approvalWaitingTasks: [], runningTasks: graph.tasks.values.map(\.snapshot),
                recentCompletions: graph.completions, recentTerminations: graph.terminations
            )
            _ = state.update(snapshot, includingWaiting: false, releaseDelay: .fiveMinutes)
        }
        apply(TestFixtures.event())
        apply(TestFixtures.event(thread: "other"))
        apply(TestFixtures.event(terminal))
        #expect(!state.isDelayingRelease)
        apply(TestFixtures.event(terminal, thread: "other"))
        #expect(state.isDelayingRelease)
        apply(TestFixtures.event(turn: "next"))
        #expect(!state.isDelayingRelease)
        apply(TestFixtures.event(terminal, turn: "next"))
        #expect(state.isDelayingRelease)
        state.rescheduleRelease(after: .immediate)
        #expect(!state.isDelayingRelease)
    }

    @Test(arguments: [false, true])
    func waitingAndMissingTasksDoNotCountAsCompletion(includingWaiting: Bool) {
        let state = KeepAliveTaskState()
        defer { state.reset() }
        let waiting = ActivitySnapshot(approvalWaitingTasks: [task], runningTasks: [], recentCompletions: [], recentTerminations: [])
        _ = state.update(running, includingWaiting: includingWaiting, releaseDelay: .oneMinute)
        _ = state.update(waiting, includingWaiting: includingWaiting, releaseDelay: .oneMinute)
        #expect(state.hasTasks(includingWaiting: includingWaiting) == includingWaiting)
        #expect(!state.isDelayingRelease)
        _ = state.update(finished, includingWaiting: includingWaiting, releaseDelay: .oneMinute)
        #expect(state.isDelayingRelease == includingWaiting)
        _ = state.update(running, includingWaiting: includingWaiting, releaseDelay: .oneMinute)
        _ = state.update(.empty, includingWaiting: includingWaiting, releaseDelay: .oneMinute)
        #expect(!state.isDelayingRelease)
        _ = state.update(running, includingWaiting: includingWaiting, releaseDelay: .immediate)
        _ = state.update(finished, includingWaiting: includingWaiting, releaseDelay: .immediate)
        #expect(!state.isDelayingRelease)
    }

    @Test func refreshAndDurationChangesKeepOriginalDeadline() {
        let state = KeepAliveTaskState()
        defer { state.reset() }
        let end = ContinuousClock.now
        _ = state.update(running, includingWaiting: false, releaseDelay: .oneMinute)
        _ = state.update(finished, includingWaiting: false, releaseDelay: .oneMinute, now: end)
        _ = state.update(finished, includingWaiting: false, releaseDelay: .oneMinute, now: end.advanced(by: .seconds(20)))
        state.rescheduleRelease(after: .fiveMinutes, now: end.advanced(by: .seconds(25)))
        #expect(state.isDelayingRelease)
        state.rescheduleRelease(after: .thirtySeconds, now: end.advanced(by: .seconds(30)))
        #expect(!state.isDelayingRelease)
    }

    @Test func expiryClearsDelayBeforeRequestingReconciliation() async throws {
        let state = KeepAliveTaskState()
        defer { state.reset() }
        let expired = TestCheckpoint()
        state.onDelayExpired = {
            #expect(!state.isDelayingRelease)
            expired.signal()
        }
        defer { state.onDelayExpired = nil }
        _ = state.update(running, includingWaiting: false, releaseDelay: .thirtySeconds)
        _ = state.update(finished, includingWaiting: false, releaseDelay: .thirtySeconds, now: .now.advanced(by: .seconds(-31)))
        #expect(try await expired.wait())
        _ = state.update(finished, includingWaiting: false, releaseDelay: .thirtySeconds)
        #expect(!state.isDelayingRelease)
    }

    private let task = ActivityTaskSnapshot(
        id: UUID(), projectName: nil, modelName: nil, effort: nil, startedAt: nil,
        stateChangedAt: TestFixtures.now, activeSubagentCount: nil, threadID: "thread"
    )

    private var running: ActivitySnapshot {
        ActivitySnapshot(approvalWaitingTasks: [], runningTasks: [task], recentCompletions: [], recentTerminations: [])
    }

    private var finished: ActivitySnapshot {
        let completion = ActivityCompletion(
            id: UUID(), taskID: task.id, projectName: nil, modelName: nil, effort: nil,
            completedAt: TestFixtures.now, duration: nil, threadID: task.threadID
        )
        return ActivitySnapshot(approvalWaitingTasks: [], runningTasks: [], recentCompletions: [completion], recentTerminations: [])
    }
}
