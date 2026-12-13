import AppKit
import Foundation
import IOKit.ps
import os

/// 低电量保护需要区分读取失败和确认没有电池, 这两种结果对上次判定的影响不同
nonisolated enum BatteryReading: Equatable {
    /// 已确认没有内置电池
    case unavailable
    /// 读取失败时无法判断是否有电池, 电量也未知
    case unreadable
    case present(BatteryStatus)

    var status: BatteryStatus? {
        guard case let .present(status) = self else {
            return nil
        }
        return status
    }

    /// 暂时读不到电量时仍显示设置项, 只有确认没有内置电池才隐藏
    var hasBattery: Bool {
        self != .unavailable
    }

    /// 日志使用的状态标识, 电量仅在触及阈值时记录
    var loggedState: String {
        switch self {
        case .unavailable: "unavailable"
        case .unreadable: "unreadable"
        case .present: "present"
        }
    }
}

nonisolated struct BatteryStatus: Equatable {
    let percent: Int
    /// 系统报告当前由电池供电时为 true
    let isOnBattery: Bool
}

/// 监测电源变化, 由调用方根据阈值决定是否解除防睡眠
@MainActor
final class PowerSourceMonitor {
    private(set) var reading = BatteryReading.unreadable

    private var onChange: (() -> Void)?
    private var runLoopSource: CFRunLoopSource?
    private var wakeObserver: NSObjectProtocol?
    private var pollTask: Task<Void, Never>?
    /// 独立记录启动状态, 注册失败时 runLoopSource 为 nil, 但唤醒观察者已安装
    private var isMonitoring = false
    /// 曾检测到内置电池后, 空列表按读取失败处理, 避免暂时枚举不到电池时解除保护
    private var hasSeenBattery = false

    /// IOKit 回调持有未保留的指针, 对象释放前必须调用 stop 移除监听
    /// Swift 6 的 nonisolated deinit 无法访问这些非 Sendable 属性
    func stop() {
        isMonitoring = false
        pollTask?.cancel()
        pollTask = nil
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
            self.runLoopSource = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        onChange = nil
    }

    /// onChange 只在读数真的变化时回调
    func start(onChange: @escaping () -> Void) {
        guard !isMonitoring else {
            return
        }
        isMonitoring = true
        self.onChange = onChange
        // 初始状态也是 unreadable, 首次读取单独处理才能记录第一次失败
        let initialReading = currentReading()
        if initialReading == .unreadable {
            AppLog.keepAlive.error("电源监听读取失败: stage=start")
        }
        reading = initialReading

        // 先监听唤醒, 即使电源通知注册失败也能在唤醒时立即补读
        // 系统未必补发睡眠期间的电量变化通知
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else {
                return
            }
            // 回调在注册时的 RunLoop 上执行, 这里是主线程
            MainActor.assumeIsolated {
                Unmanaged<PowerSourceMonitor>.fromOpaque(context)
                    .takeUnretainedValue()
                    .refresh()
            }
        }, context)?.takeRetainedValue() else {
            let details = LogFields.joined(
                "stage=createRunLoopSource",
                "action=poll"
            )
            AppLog.keepAlive.error("电源监听注册失败: \(details, privacy: .public)")
            startPolling()
            return
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        runLoopSource = source
    }

    func refresh() {
        let newReading = currentReading()
        guard newReading != reading else {
            return
        }

        // 成对记录降级和恢复, 用于确认 unreadable 期间低电量判定暂停了多久
        if case .unreadable = newReading {
            AppLog.keepAlive.error("电源监听读取失败: stage=refresh")
        } else if case .unreadable = reading {
            let state = newReading.loggedState
            AppLog.keepAlive.notice("电源监听读取已恢复: state=\(state, privacy: .public)")
        }
        reading = newReading
        onChange?()
    }

    /// 注册失败后改用轮询, 防睡眠生效期间无法靠唤醒事件补读电量
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.pollIntervalSeconds))
                guard !Task.isCancelled, let self else {
                    return
                }

                refresh()
            }
        }
    }

    /// 按当前容量与最大容量的比例计算电量, 不依赖容量字段的具体单位
    private func currentReading() -> BatteryReading {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return .unreadable
        }

        for source in sources {
            // IOPSGetPowerSourceDescription 返回借用的对象, 所有权仍属于 IOKit
            guard let description = IOPSGetPowerSourceDescription(blob, source)?
                .takeUnretainedValue() as? [String: Any],
                description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                description[kIOPSIsPresentKey] as? Bool == true else {
                continue
            }

            hasSeenBattery = true
            guard let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int,
                  maximum > 0 else {
                return .unreadable
            }

            let percent = Int((Double(current) / Double(maximum) * 100).rounded())
            // 接通电源后也可能暂停充电, 根据 Battery Power 判断供电方式, 不能只看 Is Charging
            let isOnBattery = description[kIOPSPowerSourceStateKey] as? String
                == kIOPSBatteryPowerValue
            return .present(
                BatteryStatus(
                    percent: min(max(percent, 0), 100),
                    isOnBattery: isOnBattery
                )
            )
        }

        // 已检测到内置电池后, 空列表可能只是 IOKit 正在重新枚举, 此时沿用上次的保护判定
        return hasSeenBattery ? .unreadable : .unavailable
    }

    private static let pollIntervalSeconds = 60
}
