import Darwin
import Foundation
import Testing

@Suite(.tags(.integration), .timeLimit(.minutes(1)))
struct AppServerRequestBudgetTests {
    @Test func expiredBudgetNeverSendsRequest() async throws {
        let server = try AppServerWebSocketFixture { peer in
            var byte: UInt8 = 0
            #expect(Darwin.read(peer.descriptor, &byte, 1) == 0)
        }
        defer { server.close() }
        let socketURL = server.url
        try await Task.detached {
            let session = try AccountSession(socketURL: socketURL, logStorage: nil)
            defer { session.closeImmediately() }
            let budget = AppServerRequestBudget(deadline: Date().addingTimeInterval(-1))
            #expect(throws: AppServerError.self) {
                try AppServerRequestBudget.$current.withValue(budget) {
                    let _: [String: String] = try session.perform(AppServerRequest(method: "account/read"))
                }
            }
        }.value
        try server.finish()
    }

    @Test func requestBudgetBoundsPartialFrameRead() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let server = try AppServerWebSocketFixture { peer in
            _ = try peer.readMessage()
            var header: [UInt8] = [0x81, 100, 123]
            #expect(Darwin.write(peer.descriptor, &header, header.count) == header.count)
            #expect(release.wait(timeout: .now() + 3) == .success)
        }
        defer { server.close() }
        let socketURL = server.url
        try await Task.detached {
            let session = try AccountSession(socketURL: socketURL, logStorage: nil)
            defer { session.close() }
            let started = ContinuousClock.now
            let budget = AppServerRequestBudget(deadline: Date().addingTimeInterval(0.1))
            #expect(throws: AppServerError.self) {
                try AppServerRequestBudget.$current.withValue(budget) {
                    let _: [String: String] = try session.perform(AppServerRequest(method: "account/read"))
                }
            }
            #expect(started.duration(to: .now) < .seconds(1))
            #expect(!session.isOpen)
        }.value
        release.signal()
        try server.finish()
    }

    @Test func constrainedBudgetCannotExtendMonotonicDeadline() {
        let original = AppServerRequestBudget(deadline: Date().addingTimeInterval(60))
        let movedClock = Date().addingTimeInterval(-3600)
        let constrained = original.constrained(to: original.wallDeadline, now: movedClock)
        #expect(constrained.deadline <= original.deadline)
        #expect(constrained.wallDeadline == original.wallDeadline)
    }

    @Test func expiredCreditIsRejectedBeforeConsumeEvenWithRemainingRequestBudget() async throws {
        let server = try AppServerWebSocketFixture { peer in
            try peer.completeInitialization()
            for _ in 0 ..< 2 {
                let account = try peer.readMessage()
                #expect(account["method"] as? String == "account/read")
                try peer.reply(to: account, result: ["account": ["type": "chatgpt", "email": "test@example.com", "planType": "plus"]])
            }
            // 凭证已过安全截止时间, 即使请求还没超时, 服务端也不该再收到消费请求
            var byte: UInt8 = 0
            #expect(Darwin.read(peer.descriptor, &byte, 1) == 0)
        }
        defer { server.close() }
        let socketURL = server.url
        try await Task.detached {
            let service = CodexStatusService(socketURL: socketURL, logStorage: nil)
            do {
                _ = try await service.consumeResetCredit(
                    id: "test-credit", idempotencyKey: "test-key",
                    expectedAccountIdentity: "chatgpt\u{0}test@example.com",
                    expirationDate: Date().addingTimeInterval(30),
                    budget: AppServerRequestBudget(deadline: Date().addingTimeInterval(60))
                )
                Issue.record("Credit past safety cutoff was consumed")
            } catch AutoResetServiceError.deadlineReached {
                // 离开闭包后 service 会释放连接, 服务端才能读到 EOF
            }
        }.value
        try server.finish()
    }
}
