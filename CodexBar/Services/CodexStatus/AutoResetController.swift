import AppKit
import Combine
import Foundation
import IOKit
import os

@MainActor
protocol AutoResetWakeActivity: AnyObject {
    func beginPreventingIdleSleep() -> IOReturn
    func endPreventingIdleSleep() -> IOReturn
}

extension SystemSleepService: AutoResetWakeActivity {}

/// 定时器只负责触发检查, 每张凭证的尝试次数和兑换结果由控制器跟踪
@MainActor
final class AutoResetController {
    struct Dependencies {
        var read: (AppServerRequestBudget) async throws -> AutoResetRead
        var consume: (AutoResetCandidate, String, AppServerRequestBudget) async throws -> ResetCreditConsumeResult
        var setRequested: (Bool) -> Void
        var setWakeDate: (Date?) -> Void
        var succeeded: (Int?, String) -> Void
        var failed: (AutoResetFailureNotice, String) -> Void
        var refresh: () -> Void
        var makeWakeActivity: (TimeInterval) -> any AutoResetWakeActivity = { timeout in
            SystemSleepService(sleepAssertionName: "CodexBar - Automatic Reset", timeout: timeout)
        }

        var now: () -> Date = Date.init
        var sleep: (Date) async throws -> Void = { date in
            try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
        }
    }

    private enum CreditState { case eligible, permanentlyBlocked, consumed }

    private struct Record {
        var schedule = AutoResetSchedule()
        var expirationDate: Date
        var state = CreditState.eligible
        var notifiedExpiration: Date?
    }

    private struct Target: Equatable {
        let accountIdentity: String
        let candidate: AutoResetCandidate
        var key: String {
            AutoResetIdentity.notificationToken(accountIdentity: accountIdentity, creditID: candidate.id)
        }
    }

    private struct Evaluation {
        let target: Target
        let attempt: AutoResetSchedule.Attempt
        let schedule: AutoResetSchedule
    }

    private let settings: AutoResetSettings
    private let outcomes: AnyPublisher<CodexFetchOutcome, Never>
    private let dependencies: Dependencies
    private var cancellables = Set<AnyCancellable>()
    private var scheduledTask: Task<Void, Never>?
    private var evaluationTask: Task<Void, Never>?
    private var activationTask: Task<Void, Never>?
    private var generation = 0
    private var pendingTrigger: LogTrigger?
    private var target: Target?
    private var accountIdentity: String?
    private var records: [String: Record] = [:]
    private var isStarted = false
    private var isSleeping = false
    private var isAccountBlocked = false
    private var isPreparingForTermination = false
    private(set) var scheduledDate: Date?
    private(set) var wakeDate: Date?

    convenience init(
        settings: AutoResetSettings,
        statusViewModel: CodexStatusViewModel,
        service: CodexStatusService,
        notificationService: NotificationService,
        keepAliveController: KeepAliveController
    ) {
        self.init(settings: settings, outcomes: statusViewModel.fetchOutcomes, dependencies: Dependencies(
            read: { try await service.readCreditsForAutoReset(budget: $0) },
            consume: { candidate, account, budget in
                try await service.consumeResetCredit(
                    id: candidate.id,
                    idempotencyKey: AutoResetIdentity.idempotencyKey(forCreditID: candidate.id),
                    expectedAccountIdentity: account,
                    expirationDate: candidate.expirationDate,
                    budget: budget
                )
            },
            setRequested: { keepAliveController.setAutoResetRequested($0) },
            setWakeDate: { keepAliveController.setAutoResetWakeDate($0) },
            succeeded: { notificationService.notifyAutoResetSucceeded(remainingCount: $0, dedupToken: $1) },
            failed: { notificationService.notifyAutoResetFailed(reason: $0, dedupToken: $1) },
            refresh: { statusViewModel.refreshAfterCurrent(trigger: .autoReset) }
        ))
    }

    init(settings: AutoResetSettings, outcomes: AnyPublisher<CodexFetchOutcome, Never>, dependencies: Dependencies) {
        self.settings = settings
        self.outcomes = outcomes
        self.dependencies = dependencies
    }

    deinit {
        scheduledTask?.cancel()
        evaluationTask?.cancel()
        activationTask?.cancel()
    }

    // MARK: - 启停与系统事件

    func start() {
        guard !isStarted else { return }
        isStarted = true
        dependencies.setRequested(settings.isEnabled)
        outcomes.sink { [weak self] in self?.handleOutcome($0) }.store(in: &cancellables)
        settings.$isEnabled.dropFirst().sink { [weak self] in self?.handleEnabledChange($0) }.store(in: &cancellables)
        settings.$leadTime.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, settings.isEnabled else { return }
            invalidateEvaluation()
            requestEvaluation(trigger: .settings)
        }.store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.handleSleep() }.store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.handleWake() }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.handleClockChange() }.store(in: &cancellables)
        requestEvaluation(trigger: .launch)
    }

    func stop() {
        isStarted = false
        dependencies.setRequested(false)
        cancellables.removeAll()
        cancelWork()
        target = nil
    }

    func prepareForTermination() {
        isPreparingForTermination = true
        cancelWork()
    }

    func resumeAfterTerminationCancellation() {
        isPreparingForTermination = false
        requestEvaluation(trigger: .launch)
    }

    func handleSleep() {
        isSleeping = true
        invalidateEvaluation()
        cancelTimer()
        // 系统睡眠不撤销首次执行和最终复查的唤醒预约
        refreshSchedule()
    }

    func handleWake() {
        isSleeping = false
        requestEvaluation(trigger: .wake)
    }

    func handleClockChange() {
        invalidateEvaluation()
        setWakeDate(nil)
        refreshSchedule()
        requestEvaluation(trigger: .statusRefresh)
    }

    private var isEnabled: Bool {
        isStarted && settings.isEnabled && !isPreparingForTermination
    }

    private var canEvaluate: Bool {
        isEnabled && !isSleeping && !isAccountBlocked
    }

    private func handleEnabledChange(_ enabled: Bool) {
        dependencies.setRequested(enabled)
        guard enabled else {
            cancelWork()
            target = nil
            return
        }
        activationTask?.cancel()
        activationTask = Task { @MainActor [weak self] in
            // @Published 在 willSet 发出通知, 等设置写入后再读新值
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            activationTask = nil
            requestEvaluation(trigger: .settings)
        }
    }

    private func handleOutcome(_ outcome: CodexFetchOutcome) {
        guard isStarted, !isPreparingForTermination else { return }
        switch outcome {
        case .notLoggedIn:
            blockAccount(signedOut: true)
        case .authenticationRequired:
            blockAccount(signedOut: false)
        case .notInstalled, .initializationFailed, .unsupportedVersion:
            break
        case let .data(snapshot):
            let identity = AutoResetIdentity.accountIdentity(for: snapshot.account)
            let changedAccount = accountIdentity != identity
            let wasBlocked = isAccountBlocked
            if changedAccount {
                cancelWork()
                target = nil
                accountIdentity = identity
            }
            isAccountBlocked = false
            guard !snapshot.isRateLimitsStale else {
                if changedAccount || wasBlocked {
                    requestEvaluation(trigger: .statusRefresh)
                }
                return
            }
            let previousKey = target?.key
            let previousExpiration = target?.candidate.expirationDate
            reconcile(AutoResetRead(
                accountIdentity: identity,
                availableCount: snapshot.resetCreditsAvailableCount,
                candidates: snapshot.autoResetCandidates
            ))
            if let previousKey, previousKey != target?.key || previousExpiration != target?.candidate.expirationDate {
                invalidateEvaluation()
            }
            refreshSchedule()
        }
    }

    private func blockAccount(signedOut: Bool) {
        isAccountBlocked = true
        cancelWork()
        target = nil
        if signedOut {
            accountIdentity = nil
        }
    }

    // MARK: - 执行前复查与兑换

    private func requestEvaluation(trigger: LogTrigger) {
        guard canEvaluate else { return }
        guard evaluationTask == nil else {
            pendingTrigger = trigger
            return
        }
        cancelTimer()
        let generation = generation
        evaluationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let failedTarget = await performEvaluation(trigger: trigger, generation: generation)
            finishEvaluation(retryFor: failedTarget)
        }
    }

    private func finishEvaluation(retryFor failedTarget: Target?) {
        evaluationTask = nil
        if let trigger = pendingTrigger {
            pendingTrigger = nil
            requestEvaluation(trigger: trigger)
        }
        refreshSchedule()
        // 只记录失败后实际排定的下一次检查, 普通额度刷新也会重建同一个定时器
        if let failedTarget, failedTarget == target, let scheduledDate {
            let epoch = Int64(scheduledDate.timeIntervalSince1970)
            AppLog.app.notice("自动重置重试已安排: epoch=\(epoch)")
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == self.generation && canEvaluate && !Task.isCancelled
    }

    private func performEvaluation(trigger: LogTrigger, generation: Int) async -> Target? {
        guard isCurrent(generation) else { return nil }
        let now = dependencies.now()
        var evaluation = beginDueEvaluation(now: now)
        // 复查额度会占用本次尝试的时间, 兑换请求的截止时间只能提前
        let readDeadline = evaluation?.attempt.deadline ?? now.addingTimeInterval(60)
        let timeout = readDeadline.timeIntervalSince(now)
        guard timeout > 0 else { return nil }
        let budget = AppServerRequestBudget(deadline: readDeadline, now: now)
        let activity = dependencies.makeWakeActivity(timeout)
        let holdsAssertion = activity.beginPreventingIdleSleep() == kIOReturnSuccess
        if !holdsAssertion {
            AppLog.app.error("自动重置短时防睡眠建立失败")
        }
        defer {
            if holdsAssertion, activity.endPreventingIdleSleep() != kIOReturnSuccess {
                AppLog.app.error("自动重置短时防睡眠释放失败")
            }
        }
        var transientFailure = true
        defer {
            if let evaluation {
                finishAttempt(evaluation, transientFailure: transientFailure, coversFinal: isCurrent(generation))
            }
        }
        var stage = "read"
        do {
            let read = try await dependencies.read(budget)
            guard isCurrent(generation) else { return nil }
            reconcile(read)
            guard let currentTarget = target else { return nil }
            // 复查时若已换成另一张凭证, 不能按原凭证的计划兑换
            if let evaluation, evaluation.target.key != currentTarget.key {
                return nil
            }
            guard read.candidates != nil else {
                guard let evaluation else { return nil }
                logFailure(stage: stage, reason: "missingCreditDetails")
                return evaluation.target
            }
            // 有效期变更后可能还没到执行时间, 按最新凭证重新判断
            if evaluation?.target.candidate.expirationDate != currentTarget.candidate.expirationDate {
                evaluation = beginDueEvaluation(now: dependencies.now())
            }
            guard let evaluation, records[evaluation.target.key]?.state == .eligible, isCurrent(generation) else { return nil }
            let deadline = min(evaluation.attempt.deadline, AutoResetSchedule.cutoff(for: currentTarget.candidate.expirationDate))
            guard dependencies.now() < deadline else {
                logFailure(stage: stage, reason: "deadlineReached")
                return evaluation.target
            }
            records[currentTarget.key]?.schedule = evaluation.schedule
            updateWakeDate(during: evaluation)
            AppLog.app.notice("自动重置开始: trigger=\(trigger.rawValue, privacy: .public)")
            stage = "consume"
            let result = try await dependencies.consume(
                currentTarget.candidate, currentTarget.accountIdentity,
                budget.constrained(to: deadline, now: dependencies.now())
            )
            transientFailure = false
            handleConsumeResult(result, evaluation: evaluation, isCurrent: isCurrent(generation))
            return nil
        } catch {
            guard isCurrent(generation), !(error is CancellationError) else { return nil }
            handleFailure(error, stage: stage, evaluation: evaluation)
            return evaluation?.target
        }
    }

    // MARK: - 尝试次数与处理结果

    private func beginDueEvaluation(now: Date) -> Evaluation? {
        guard let target, var record = records[target.key], record.state == .eligible,
              let attempt = record.schedule.begin(expirationDate: target.candidate.expirationDate, leadTime: settings.leadTime.duration, now: now) else { return nil }
        let evaluation = Evaluation(target: target, attempt: attempt, schedule: record.schedule)
        updateWakeDate(during: evaluation)
        return evaluation
    }

    /// 凭证已经兑换或有效期已变时丢弃旧尝试的回调, 避免覆盖最新计划
    private func finishAttempt(_ evaluation: Evaluation, transientFailure: Bool, coversFinal: Bool) {
        guard var record = records[evaluation.target.key],
              record.state != .consumed,
              record.expirationDate == evaluation.target.candidate.expirationDate else {
            return
        }
        record.schedule = evaluation.schedule
        record.schedule.finish(
            evaluation.attempt,
            transientFailure: transientFailure,
            leadTime: settings.leadTime.duration,
            now: dependencies.now()
        )
        if coversFinal {
            record.schedule.coverFinalIfNeeded(
                evaluation.attempt,
                expirationDate: record.expirationDate,
                transientFailure: transientFailure,
                now: dependencies.now()
            )
        }
        records[evaluation.target.key] = record
    }

    private func handleConsumeResult(_ result: ResetCreditConsumeResult, evaluation: Evaluation, isCurrent: Bool) {
        let attempted = evaluation.target
        switch result.outcome {
        case .reset, .alreadyRedeemed:
            // 即使本轮检查已经失效, 也要记下已确认的兑换, 防止重复使用同一张凭证
            var record = records[attempted.key] ?? Record(expirationDate: attempted.candidate.expirationDate)
            let wasConsumed = record.state == .consumed
            record.state = .consumed
            records[attempted.key] = record
            if !wasConsumed {
                let remaining = result.refreshedRead.flatMap { $0.accountIdentity == attempted.accountIdentity ? $0.availableCount : nil }
                dependencies.succeeded(remaining, attempted.key)
            }
            if target?.key == attempted.key {
                target = nil
            }
            // 只有当前这轮读回的凭证才能改变唤醒计划
            if isCurrent, let read = result.refreshedRead {
                reconcile(read)
            }
            dependencies.refresh()
            AppLog.app.notice("自动重置完成: outcome=\(result.outcome.rawValue, privacy: .public)")
        case .nothingToReset, .noCredit:
            guard isCurrent else { return }
            if let read = result.refreshedRead {
                reconcile(read)
            }
            if result.outcome == .noCredit {
                dependencies.refresh()
            }
            AppLog.app.notice("自动重置等待复查: outcome=\(result.outcome.rawValue, privacy: .public)")
        }
    }

    private func logFailure(stage: String, reason: String) {
        AppLog.app.error("自动重置失败: stage=\(stage, privacy: .public); reason=\(reason, privacy: .public)")
    }

    private func handleFailure(_ error: Error, stage: String, evaluation: Evaluation?) {
        let key = evaluation?.target.key ?? target?.key
        switch error {
        case let error as AutoResetServiceError:
            logFailure(stage: stage, reason: String(describing: error))
            if case .accountChanged = error {
                target = nil
                dependencies.refresh()
            }
            return
        case let error as AppServerError where error.isAuthenticationRequired:
            logFailure(stage: stage, reason: "authentication")
            if let key {
                dependencies.failed(.authentication, key)
            }
            if case .notLoggedIn = error {
                blockAccount(signedOut: true)
            } else {
                blockAccount(signedOut: false)
            }
            dependencies.refresh()
            return
        case let error as AppServerError where error.isProtocolOrParameterFailure:
            logFailure(stage: stage, reason: "protocolOrParameter")
        case AppServerError.serverTimeout:
            logFailure(stage: stage, reason: "timeout")
            return
        case let error as AppServerError:
            logFailure(stage: stage, reason: error.isTransportFailure ? "transport" : "server")
            return
        default:
            logFailure(stage: stage, reason: "unknown")
        }
        guard let key else { return }
        if records[key]?.state == .eligible {
            records[key]?.state = .permanentlyBlocked
        }
        dependencies.failed(.permanent, key)
    }

    // MARK: - 凭证核对与唤醒计划

    private func reconcile(_ read: AutoResetRead) {
        let now = dependencies.now()
        records = records.filter { $0.value.expirationDate > now.addingTimeInterval(-86400) }
        if accountIdentity != read.accountIdentity {
            target = nil
            accountIdentity = read.accountIdentity
        }
        guard read.availableCount != 0 else {
            target = nil
            return
        }
        guard let candidates = read.candidates else { return }
        // 先核对旧目标, 避免把已清理凭证的通知状态写入新记录
        if let target, let expired = candidates.first(where: { $0.id == target.candidate.id && $0.expirationDate <= now }) {
            notifyExpirationIfNeeded(key: target.key, expirationDate: expired.expirationDate)
        }

        var earliest: AutoResetCandidate?
        for candidate in candidates {
            let key = AutoResetIdentity.notificationToken(accountIdentity: read.accountIdentity, creditID: candidate.id)
            var record = records[key] ?? Record(expirationDate: candidate.expirationDate)
            record.expirationDate = candidate.expirationDate
            records[key] = record

            guard candidate.expirationDate > now, record.state == .eligible else { continue }
            if let earliest, (earliest.expirationDate, earliest.id) <= (candidate.expirationDate, candidate.id) { continue }
            earliest = candidate
        }
        target = earliest.map { Target(accountIdentity: read.accountIdentity, candidate: $0) }
    }

    private func notifyExpirationIfNeeded(key: String, expirationDate: Date) {
        guard records[key]?.notifiedExpiration != expirationDate else { return }
        records[key]?.notifiedExpiration = expirationDate
        if isEnabled {
            logFailure(stage: "reconcile", reason: "expired")
        }
        dependencies.failed(.expired, key)
    }

    private func refreshSchedule() {
        cancelTimer()
        guard isEnabled, let target, var record = records[target.key], record.state == .eligible else {
            setWakeDate(nil)
            return
        }
        if evaluationTask != nil {
            let finalDate = target.candidate.expirationDate.addingTimeInterval(-AutoResetSchedule.finalLeadTime)
            setWakeDate(finalDate > dependencies.now() ? finalDate : nil)
            return
        }
        let plan = record.schedule.plan(
            expirationDate: target.candidate.expirationDate,
            leadTime: settings.leadTime.duration,
            now: dependencies.now()
        )
        records[target.key] = record
        setWakeDate(plan?.wakeDate)
        guard let plan, !isSleeping else { return }
        scheduledDate = plan.evaluationDate
        let generation = generation
        scheduledTask = Task { @MainActor [weak self, sleep = dependencies.sleep] in
            do { try await sleep(plan.evaluationDate) } catch { return }
            guard let self, !Task.isCancelled, generation == self.generation else { return }
            scheduledTask = nil
            scheduledDate = nil
            requestEvaluation(trigger: .auto)
        }
    }

    private func updateWakeDate(during evaluation: Evaluation) {
        let finalDate = evaluation.target.candidate.expirationDate.addingTimeInterval(-AutoResetSchedule.finalLeadTime)
        setWakeDate(evaluation.attempt.phase == .final || finalDate <= dependencies.now() ? nil : finalDate)
    }

    private func setWakeDate(_ date: Date?) {
        guard date != wakeDate else { return }
        wakeDate = date
        dependencies.setWakeDate(date)
    }

    private func cancelTimer() {
        scheduledTask?.cancel()
        scheduledTask = nil
        scheduledDate = nil
    }

    private func invalidateEvaluation() {
        generation += 1
        evaluationTask?.cancel()
        // 保留任务引用直到本轮结束, 后续触发先排队, 避免同时兑换同一张凭证
    }

    private func cancelWork() {
        cancelTimer()
        setWakeDate(nil)
        activationTask?.cancel()
        activationTask = nil
        pendingTrigger = nil
        invalidateEvaluation()
    }
}
