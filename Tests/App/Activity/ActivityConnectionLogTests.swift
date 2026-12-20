import Testing

struct ActivityConnectionLogTests {
    private let closed = AppServerError.serverConnectionClosed

    @Test(arguments: [false, true])
    func restartDisconnectIsExpectedOnlyUntilRecovery(commandFinishesFirst: Bool) {
        var log = ActivityConnectionLog()
        let now = ContinuousClock.now
        #expect(log.restartChanged(.started, isConnected: true) == nil)
        if commandFinishesFirst {
            #expect(log.restartChanged(.succeeded, isConnected: true, now: now) == nil)
        }
        #expect(log.failed(closed, hasConnected: true, now: now + .milliseconds(100)) == .daemonRestart)
        #expect(log.connected() != nil)
        if !commandFinishesFirst {
            #expect(log.restartChanged(.succeeded, isConnected: true) == nil)
        }
        #expect(log.failed(closed, hasConnected: true) == .disconnected)
        #expect(log.failed(closed, hasConnected: true) == nil)
    }

    @Test func failedReconnectAfterRestartIsReportedOnce() {
        var log = ActivityConnectionLog()
        #expect(log.restartChanged(.started, isConnected: true) == nil)
        #expect(log.failed(closed, hasConnected: true) == .daemonRestart)
        #expect(log.failed(closed, hasConnected: true) == nil)
        #expect(log.restartChanged(.succeeded, isConnected: false) == nil)
        #expect(log.failed(closed, hasConnected: true) == .reconnectFailed)
        #expect(log.failed(closed, hasConnected: true) == nil)
        #expect(log.connected() != nil)
        #expect(log.connected() == nil)
    }

    @Test(arguments: [false, true])
    func nextRestartTakesOverPendingReconnect(succeeds: Bool) {
        var log = ActivityConnectionLog()
        #expect(log.restartChanged(.started, isConnected: true) == nil)
        #expect(log.failed(closed, hasConnected: true) == .daemonRestart)
        #expect(log.restartChanged(.succeeded, isConnected: false) == nil)

        #expect(log.restartChanged(.started, isConnected: false) == nil)
        #expect(log.failed(closed, hasConnected: true) == nil)
        if succeeds {
            #expect(log.restartChanged(.succeeded, isConnected: false) == nil)
            #expect(log.failed(closed, hasConnected: true) == .reconnectFailed)
        } else {
            #expect(log.restartChanged(.failed, isConnected: false) == .disconnected)
        }
        #expect(log.failed(closed, hasConnected: true) == nil)
        #expect(log.connected() != nil)
        #expect(log.failed(closed, hasConnected: true) == .disconnected)
    }

    @Test func restartDoesNotTakeOverAnUnexpectedDisconnect() {
        var log = ActivityConnectionLog()
        #expect(log.failed(closed, hasConnected: true) == .disconnected)
        #expect(log.restartChanged(.started, isConnected: false) == nil)
        #expect(log.restartChanged(.succeeded, isConnected: false) == nil)
        #expect(log.failed(closed, hasConnected: true) == nil)
        #expect(log.connected() != nil)
    }

    @Test(arguments: [false, true])
    func failedRestartPreservesDisconnectError(disconnectFirst: Bool) {
        var log = ActivityConnectionLog()
        #expect(log.restartChanged(.started, isConnected: true) == nil)
        if disconnectFirst {
            #expect(log.failed(closed, hasConnected: true) == .daemonRestart)
            #expect(log.restartChanged(.failed, isConnected: false) == .disconnected)
        } else {
            #expect(log.restartChanged(.failed, isConnected: true) == nil)
            #expect(log.failed(closed, hasConnected: true) == .disconnected)
        }
        #expect(log.failed(closed, hasConnected: true) == nil)
    }

    @Test func restartDoesNotHideInitialProtocolOrUnrelatedFailures() {
        var log = ActivityConnectionLog()
        #expect(log.restartChanged(.started, isConnected: false) == nil)
        #expect(log.failed(closed, hasConnected: false) == .initialConnectionFailed)
        #expect(log.connected() != nil)
        #expect(log.restartChanged(.started, isConnected: true) == nil)
        #expect(log.failed(AppServerError.invalidServerResponse, hasConnected: true) == .disconnected)
        #expect(log.restartChanged(.succeeded, isConnected: false) == nil)
        #expect(log.failed(closed, hasConnected: true) == nil)
        #expect(log.connected() != nil)
        let now = ContinuousClock.now
        #expect(log.restartChanged(.started, isConnected: true) == nil)
        #expect(log.restartChanged(.succeeded, isConnected: true, now: now) == nil)
        #expect(log.failed(closed, hasConnected: true, now: now + .seconds(2)) == .disconnected)
    }
}
