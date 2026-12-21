import Foundation
import IOKit.pwr_mgt

struct PowerHelperWakeScheduler: Sendable {
    var replace: @Sendable (Date?) -> IOReturn
    var eventCount: @Sendable () -> Int

    static let system = Self(replace: replaceSchedule, eventCount: { ownedEvents().count })

    static let owner = CodexBarPowerHelperIPC.serviceIdentifier + ".auto-reset"

    /// 先清除本应用的旧计划, 清理失败时停止替换, 避免同一目标留下多个唤醒事件
    private static func replaceSchedule(with date: Date?) -> IOReturn {
        let cancelResult = cancelOwnedEvents()
        guard cancelResult == kIOReturnSuccess else {
            return cancelResult
        }

        guard let date else {
            return kIOReturnSuccess
        }
        let scheduleResult = IOPMSchedulePowerEvent(
            date as CFDate,
            owner as CFString,
            kIOPMAutoWake as CFString
        )
        guard scheduleResult == kIOReturnSuccess else {
            return scheduleResult
        }

        // 调度成功后回读系统计划, 确认属于 CodexBar 的唤醒事件只有一条且时间正确
        let events = ownedEvents()
        guard events.count == 1,
              let scheduledDate = events[0][kIOPMPowerEventTimeKey] as? Date,
              abs(scheduledDate.timeIntervalSince(date)) <= verificationTolerance else {
            return kIOReturnError
        }
        return kIOReturnSuccess
    }

    private static func cancelOwnedEvents() -> IOReturn {
        var firstFailure: IOReturn?
        for event in ownedEvents() {
            guard let eventDate = event[kIOPMPowerEventTimeKey] as? Date else {
                firstFailure = firstFailure ?? kIOReturnBadArgument
                continue
            }

            let result = IOPMCancelScheduledPowerEvent(
                eventDate as CFDate,
                owner as CFString,
                kIOPMAutoWake as CFString
            )
            if result != kIOReturnSuccess,
               result != kIOReturnNotFound {
                firstFailure = firstFailure ?? result
            }
        }

        // 事件可能在查询和取消之间触发, 以最后一次读取的系统计划判断是否还要重试
        guard ownedEvents().isEmpty else {
            return firstFailure ?? kIOReturnError
        }
        return kIOReturnSuccess
    }

    private static func ownedEvents() -> [NSDictionary] {
        guard let events = IOPMCopyScheduledPowerEvents()?.takeRetainedValue() else {
            return []
        }

        return (events as NSArray).compactMap { value in
            guard let event = value as? NSDictionary,
                  event[kIOPMPowerEventAppNameKey] as? String == owner,
                  event[kIOPMPowerEventTypeKey] as? String == kIOPMAutoWake else {
                return nil
            }
            return event
        }
    }

    private static let verificationTolerance: TimeInterval = 1
}
