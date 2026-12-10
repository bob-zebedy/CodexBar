import Foundation
import Testing

struct StatusRefreshIntervalTests {
    @Test(arguments: CodexStatusRefreshInterval.allCases)
    func dataUpdateIntervalPersistsAndUpdatesCountdown(_ interval: CodexStatusRefreshInterval) throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let service = makeStatusService(suiteName: preferences.suite)
        let model = CodexStatusViewModel(service: service, defaults: preferences.defaults)
        #expect(model.refreshIntervalOption == .oneMinute)
        model.setRefreshIntervalOption(interval)
        #expect(model.autoRefreshIntervalSeconds == interval.seconds)
        let restored = CodexStatusViewModel(service: service, defaults: preferences.defaults)
        #expect(restored.refreshIntervalOption == interval)
        #expect(restored.autoRefreshIntervalSeconds == interval.seconds)
        #expect(!model.isRefreshing)
        #expect(model.autoRefreshCountdownStartedAt == nil)
    }

    @Test(arguments: [0, -60, 90, 1200])
    func invalidRefreshIntervalUsesDefault(_ seconds: Int) throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        preferences.defaults.set(seconds, forKey: "DataUpdate.intervalSeconds")
        let model = CodexStatusViewModel(
            service: makeStatusService(suiteName: preferences.suite),
            defaults: preferences.defaults
        )
        #expect(model.refreshIntervalOption == .oneMinute)
    }

    @Test func dataUpdateIntervalRespectsElapsedTimeAndNewRefreshOrigin() {
        let start = TestFixtures.now
        let now = start.addingTimeInterval(150)
        #expect(CodexStatusRefreshInterval.tenMinutes.remainingTime(since: start, now: now) == 450)
        #expect(CodexStatusRefreshInterval.threeMinutes.remainingTime(since: start, now: now) == 30)
        #expect(CodexStatusRefreshInterval.twoMinutes.remainingTime(since: start, now: now) == 0)
        #expect(CodexStatusRefreshInterval.oneMinute.remainingTime(since: nil, now: now) == 0)
        #expect(CodexStatusRefreshInterval.oneMinute.remainingTime(since: start, now: start.addingTimeInterval(60)) == 0)
        #expect(CodexStatusRefreshInterval.fiveMinutes.remainingTime(since: now, now: now) == 300)
    }

    private nonisolated func makeStatusService(suiteName: String) -> CodexStatusService {
        CodexStatusService(socketURL: URL(fileURLWithPath: "/tmp/\(suiteName).sock"), logStorage: nil)
    }
}
