import Foundation

nonisolated enum BridgeTurnStatus: String, CaseIterable {
    case idle, running, waiting, completed, interrupted, failed, unknown

    static let active: [Self] = [.running, .waiting]

    var isActive: Bool {
        Self.active.contains(self)
    }

    /// idle 和 unknown 都不能证明轮次已经结束, 此时仍需等待上游确认
    var isTerminal: Bool {
        switch self {
        case .completed, .interrupted, .failed: true
        case .idle, .running, .waiting, .unknown: false
        }
    }

    init(upstream value: BridgeJSON) {
        switch value {
        case "inProgress": self = .running
        case "completed": self = .completed
        case "interrupted": self = .interrupted
        case "failed": self = .failed
        default: self = .unknown
        }
    }
}

nonisolated struct BridgeTurnKey: Hashable {
    let task: String
    let turn: String
}
