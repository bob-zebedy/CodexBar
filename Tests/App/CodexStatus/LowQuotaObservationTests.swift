import Foundation
import Testing

struct LowQuotaObservationTests {
    @Test(arguments: [(5, true), (80, false)])
    func newCycleNotifiesOnceAtFirstLowReading(initialPercent: Int, immediately: Bool) {
        var observation = NotificationService.LowQuotaObservation()
        let reset = TestFixtures.now
        let nextReset = reset.addingTimeInterval(18000)
        let results = [
            observation.observe(remainingPercent: 5, resetsAt: reset, thresholdPercent: 10),
            observation.observe(remainingPercent: 4, resetsAt: reset, thresholdPercent: 10),
            observation.observe(remainingPercent: initialPercent, resetsAt: nextReset, thresholdPercent: 10),
            observation.observe(remainingPercent: 10, resetsAt: nextReset, thresholdPercent: 10),
            observation.observe(remainingPercent: 9, resetsAt: nextReset, thresholdPercent: 10)
        ]
        #expect(results == [true, false, immediately, !immediately, false])
    }

    @Test(arguments: [(-61.0, true), (-60.0, false), (60.0, false), (61.0, true)])
    func resetTimeDriftDeterminesWhetherANewCycleStarts(_ drift: TimeInterval, startsNewCycle: Bool) {
        var observation = NotificationService.LowQuotaObservation()
        let firstLow = observation.observe(remainingPercent: 5, resetsAt: TestFixtures.now, thresholdPercent: 10)
        #expect(firstLow)
        let driftedLow = observation.observe(remainingPercent: 5, resetsAt: TestFixtures.now.addingTimeInterval(drift), thresholdPercent: 10)
        #expect(driftedLow == startsNewCycle)
        let returnedLow = observation.observe(remainingPercent: 4, resetsAt: TestFixtures.now, thresholdPercent: 10)
        #expect(returnedLow == startsNewCycle)
    }

    @Test func thresholdCrossingAndMissingResetRetainTheirMeaning() {
        var observation = NotificationService.LowQuotaObservation()
        let aboveThreshold = observation.observe(remainingPercent: 50, resetsAt: TestFixtures.now, thresholdPercent: 10)
        #expect(!aboveThreshold)
        let atThreshold = observation.observe(remainingPercent: 10, resetsAt: TestFixtures.now, thresholdPercent: 10)
        #expect(atThreshold)
        let missingReset = observation.observe(remainingPercent: 5, resetsAt: nil, thresholdPercent: 10)
        #expect(!missingReset)
        let restoredReset = observation.observe(remainingPercent: 5, resetsAt: TestFixtures.now, thresholdPercent: 10)
        #expect(restoredReset)
    }
}
