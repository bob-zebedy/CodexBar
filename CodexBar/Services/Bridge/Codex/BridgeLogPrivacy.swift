import Foundation

/// 按线程来源决定其他连接写日志时是否隐藏消息正文, 业务处理仍使用原始消息
final nonisolated class BridgeLogPrivacy: @unchecked Sendable {
    static let shared = BridgeLogPrivacy(interactive: .shared)
    let interactive: BridgeInteractiveThreadRegistry?
    private static let limit = 8192
    private let lock = NSLock()
    private var privateThreads = Set<String>()
    private var publicRoots = Set<String>()
    private var lineages: [String: Lineage] = [:]
    private var children: [String: Set<String>] = [:]
    private var linkCount = 0
    private var rootsAtLineageLimit: Set<String>?
    private var registryRevision: BridgeInteractiveThreadRegistry.Revision?
    private var cachedRedactions: [String: Bool] = [:]
    private var saturated = false
    private var restoring = false

    init(interactive: BridgeInteractiveThreadRegistry? = nil) {
        self.interactive = interactive
    }

    func beginRestoration() {
        lock.withLock {
            restoring = true
            if rootsAtLineageLimit != nil {
                protectAllThreads()
            }
        }
    }

    func finishRestoration() {
        lock.withLock { restoring = false }
    }

    func register(_ id: String) {
        lock.withLock { registerPrivate(id) }
    }

    private func registerPrivate(_ id: String) {
        guard !saturated, !privateThreads.contains(id) else { return }
        cachedRedactions.removeAll(keepingCapacity: true)
        var pending = [id]
        while let next = pending.popLast(), !saturated {
            guard privateThreads.insert(next).inserted else { continue }
            guard privateThreads.count <= Self.limit else {
                protectAllThreads()
                return
            }
            publicRoots.remove(next)
            if let descendants = children.removeValue(forKey: next) {
                pending.append(contentsOf: descendants)
            }
            removeLineage(next)
        }
    }

    private func removeLineage(_ id: String) {
        if let removed = lineages.removeValue(forKey: id) {
            linkCount -= removed.ancestors.count
            for ancestor in removed.ancestors {
                children[ancestor]?.remove(id)
                if children[ancestor]?.isEmpty == true {
                    children[ancestor] = nil
                }
            }
        }
    }

    private func protectAllThreads() {
        saturated = true
        privateThreads.removeAll()
        publicRoots.removeAll()
        lineages.removeAll()
        children.removeAll()
        rootsAtLineageLimit = nil
        cachedRedactions.removeAll()
        linkCount = 0
    }

    // MARK: - 线程来源与祖先关系

    private struct Lineage {
        var ancestors: Set<String>
        var hasParent: Bool
    }

    private struct ThreadEntry {
        let id: String
        let lineage: Lineage
        let bridgeSource: Bool
        let ordinaryRoot: Bool?

        init?(_ entry: [String: Any]) {
            guard let id = entry["id"] as? String else { return nil }
            self.id = id
            let source: WireActivityThreadSource? = if let name = entry["source"] as? String {
                WireActivityThreadSource(.string(name))
            } else if let object = entry["source"] as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: object) {
                try? JSONDecoder().decode(WireActivityThreadSource.self, from: data)
            } else {
                nil
            }
            var ancestors = Set([entry["parentThreadId"] as? String, entry["forkedFromId"] as? String, source?.parentThreadID].compactMap(\.self))
            let hasParent = !ancestors.isEmpty
            if let session = entry["sessionId"] as? String, session != id {
                ancestors.insert(session)
            }
            lineage = Lineage(ancestors: ancestors, hasParent: hasParent)
            let threadSource = entry["threadSource"] as? String
            bridgeSource = threadSource == "codexbar_bridge"
            if entry["source"] != nil, source?.origin != .main {
                ordinaryRoot = false
            } else if source?.origin == .main, let threadSource, threadSource != "user" || entry["preview"] != nil {
                // 预览为空的 user 线程可能还在等 Bridge 登记, 此时不能把它当作普通线程
                ordinaryRoot = threadSource != "user" || (entry["preview"] as? String)?.isEmpty == false
            } else {
                ordinaryRoot = nil
            }
        }
    }

    private func remember(_ entry: ThreadEntry) {
        guard !saturated, !privateThreads.contains(entry.id) else { return }
        if entry.bridgeSource || !entry.lineage.ancestors.isDisjoint(with: privateThreads) {
            registerPrivate(entry.id)
            return
        }
        if let rootsAtLineageLimit, lineages[entry.id] == nil, !rootsAtLineageLimit.contains(entry.id), !publicRoots.contains(entry.id) {
            return
        }
        if !entry.lineage.ancestors.isEmpty {
            var lineage = lineages[entry.id] ?? Lineage(ancestors: [], hasParent: false)
            let additional = entry.lineage.ancestors.subtracting(lineage.ancestors)
            guard !additional.isEmpty || entry.lineage.hasParent && !lineage.hasParent else { return }
            publicRoots.remove(entry.id)
            if !additional.isEmpty, rootsAtLineageLimit != nil || linkCount + additional.count > Self.limit {
                if restoring {
                    protectAllThreads()
                    return
                }
                // 缓存满后仍可沿已知的祖先关系追溯来源
                // 一旦漏记过祖先, 即使直接父线程看似普通也要继续隐藏正文
                if rootsAtLineageLimit == nil {
                    rootsAtLineageLimit = Set(children.keys).subtracting(lineages.keys)
                }
                rootsAtLineageLimit?.remove(entry.id)
                removeLineage(entry.id)
            } else {
                lineage.ancestors.formUnion(additional)
                for ancestor in additional {
                    children[ancestor, default: []].insert(entry.id)
                }
                linkCount += additional.count
                lineage.hasParent = lineage.hasParent || entry.lineage.hasParent
                lineages[entry.id] = lineage
            }
        } else if let ordinary = entry.ordinaryRoot, lineages[entry.id] == nil {
            if ordinary {
                guard publicRoots.insert(entry.id).inserted else { return }
                if publicRoots.count > Self.limit {
                    publicRoots.removeAll()
                }
            } else if publicRoots.remove(entry.id) == nil {
                return
            }
        } else {
            return
        }
        cachedRedactions.removeAll(keepingCapacity: true)
    }

    // MARK: - 日志正文的隐藏条件

    private func shouldRedact(_ id: String, registry: BridgeInteractiveThreadRegistry?) -> Bool {
        if let cached = cachedRedactions[id] {
            return cached
        }
        let redacts = checkMarkersAndLineage(id, registry: registry)
        if cachedRedactions.count >= Self.limit {
            cachedRedactions.removeAll(keepingCapacity: true)
        }
        cachedRedactions[id] = redacts
        return redacts
    }

    private func checkMarkersAndLineage(_ id: String, registry: BridgeInteractiveThreadRegistry?) -> Bool {
        var visiting = Set<String>()
        var checked = Set<String>()
        var pending = [(id: id, leaving: false)]
        var ordinary = true
        while let node = pending.popLast() {
            if node.leaving {
                visiting.remove(node.id)
                checked.insert(node.id)
                continue
            }
            guard !checked.contains(node.id) else { continue }
            if privateThreads.contains(node.id) || registry?.contains(node.id) == true {
                registerPrivate(node.id)
                return true
            }
            guard let lineage = lineages[node.id] else {
                checked.insert(node.id)
                if !publicRoots.contains(node.id), registry != nil || rootsAtLineageLimit?.contains(node.id) != true {
                    ordinary = false
                }
                continue
            }
            guard visiting.insert(node.id).inserted else {
                ordinary = false
                continue
            }
            if !lineage.hasParent {
                ordinary = false
            }
            pending.append((node.id, true))
            pending.append(contentsOf: lineage.ancestors.map { ($0, false) })
        }
        return !ordinary
    }

    func trackThreadsAndCheckRedaction(_ object: [String: Any]?, threadID: String? = nil, method: String? = nil) -> Bool {
        let params = object?["params"] as? [String: Any]
        let result = object?["result"] as? [String: Any]
        let thread = ((params?["thread"] ?? result?["thread"]) as? [String: Any]).flatMap(ThreadEntry.init)
        let requestThread = params?["threadId"] as? String ?? threadID
        let id = thread?.id ?? requestThread
        return lock.withLock {
            if let thread {
                remember(thread)
            }
            if restoring {
                // 恢复期间还不知道哪些线程属于 Bridge, 只放行不带线程标识的账户消息
                let method = method ?? object?["method"] as? String
                return method?.hasPrefix("account/") != true || id != nil
            }
            guard let id else { return false }
            if saturated || privateThreads.contains(id) {
                return true
            }
            if let requestThread, requestThread != id, privateThreads.contains(requestThread) {
                return true
            }
            var registry: BridgeInteractiveThreadRegistry?
            if let interactive {
                switch interactive.availability {
                case .absent:
                    if registryRevision != nil {
                        cachedRedactions.removeAll(keepingCapacity: true)
                        return true
                    }
                case .unavailable:
                    cachedRedactions.removeAll(keepingCapacity: true)
                    return true
                case let .ready(revision):
                    // 其他进程也能登记线程, 目录变化后要重新检查线程及其祖先的标记
                    if registryRevision != revision {
                        cachedRedactions.removeAll(keepingCapacity: true)
                        registryRevision = revision
                    }
                    registry = interactive
                }
            }
            guard registry != nil || rootsAtLineageLimit != nil else { return false }
            if let requestThread, requestThread != id, shouldRedact(requestThread, registry: registry) {
                return true
            }
            return shouldRedact(id, registry: registry)
        }
    }
}
