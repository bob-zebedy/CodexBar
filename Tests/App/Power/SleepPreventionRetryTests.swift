import Foundation
import Testing

struct SleepPreventionRetryTests {
    @Test(arguments: [false, true])
    func retryBudgetBlocksActivityUpdatesUntilTargetChanges(requested: Bool) {
        var retry = SleepPreventionRetry()
        let delays: [Duration] = [.seconds(2), .seconds(4)]
        #expect(retry.allowsRequest(isRetry: false))
        for delay in delays {
            let scheduledDelay = retry.nextDelay(for: requested, delays: delays)
            #expect(scheduledDelay == delay)
            #expect(!retry.allowsRequest(isRetry: false))
            #expect(retry.allowsRequest(isRetry: true))
            retry.recordFailure(for: requested)
        }
        let exhaustedDelay = retry.nextDelay(for: requested, delays: delays)
        #expect(exhaustedDelay == nil)
        #expect(!retry.allowsRequest(isRetry: false))
        #expect(retry.requested == requested)
        #expect(retry.attempt == delays.count)

        retry.recordFailure(for: !requested)
        #expect(retry.requested == !requested)
        #expect(retry.attempt == 0)
        #expect(!retry.allowsRequest(isRetry: false))
        let changedTargetDelay = retry.nextDelay(for: !requested, delays: delays)
        #expect(changedTargetDelay == delays.first)
        #expect(retry.attempt == 1)
    }
}
