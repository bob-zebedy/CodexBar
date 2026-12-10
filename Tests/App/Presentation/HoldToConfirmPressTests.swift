import Testing

struct HoldToConfirmPressTests {
    @Test
    func confirmsOnlyAfterFullHoldAndOnlyOnce() {
        let start = SuspendingClock.now
        let beforeDeadline = start.advanced(by: .milliseconds(999))
        let deadline = start.advanced(by: .seconds(1))
        var press = HoldToConfirmPress()

        #expect(press.begin(at: start) == true)
        #expect(press.progress == 0)
        #expect(press.advance(at: beforeDeadline) == true)
        #expect(press.progress < 1)
        #expect(press.advance(at: deadline) == false)
        #expect(press.progress == 1)

        press.release(at: deadline)
        #expect(press.hasCompletedHold)
        #expect(press.advance(at: deadline) == false)
        #expect(press.begin(at: deadline) == false)
    }

    @Test
    func releaseRetractsFromDisplayedProgress() {
        let start = SuspendingClock.now
        let lastFrame = start.advanced(by: .milliseconds(500))
        let releasedAt = lastFrame.advanced(by: .milliseconds(10))
        let halfway = releasedAt.advanced(by: .milliseconds(70))
        let retractedAt = releasedAt.advanced(by: .milliseconds(140))
        var press = HoldToConfirmPress()

        #expect(press.begin(at: start) == true)
        #expect(press.advance(at: lastFrame) == true)
        press.release(at: releasedAt)
        #expect(press.advance(at: releasedAt) == true)
        #expect(press.progress == 0.5)
        #expect(press.advance(at: halfway) == true)
        #expect(press.progress == 0.25)

        press.release(at: halfway)
        #expect(press.advance(at: retractedAt) == false)
        #expect(press.progress == 0)
        #expect(press.advance(at: start.advanced(by: .seconds(1))) == false)
        #expect(!press.hasCompletedHold)
    }

    @Test(arguments: [(35, 0.375, 625), (70, 0.25, 750), (140, 0, 1000)])
    func repressUsesProgressAtEventTime(elapsedMilliseconds: Int, expectedProgress: Double, remainingMilliseconds: Int) {
        let start = SuspendingClock.now
        let releasedAt = start.advanced(by: .milliseconds(500))
        let resumedAt = releasedAt.advanced(by: .milliseconds(elapsedMilliseconds))
        let deadline = resumedAt.advanced(by: .milliseconds(remainingMilliseconds))
        var press = HoldToConfirmPress()

        #expect(press.begin(at: start) == true)
        #expect(press.advance(at: releasedAt) == true)
        press.release(at: releasedAt)

        #expect(press.begin(at: resumedAt) == true)
        #expect(press.progress == expectedProgress)
        #expect(press.advance(at: resumedAt) == true)
        #expect(press.progress == expectedProgress)
        #expect(press.advance(at: deadline.advanced(by: .milliseconds(-1))) == true)
        #expect(press.progress < 1)
        #expect(press.advance(at: deadline) == false)
        #expect(press.hasCompletedHold)
    }
}
