import os

/// ViewModel 在 MainActor 上用它协调刷新任务
final nonisolated class RefreshTaskCoordinator: Sendable {
    private struct State {
        var task: Task<Void, Never>?
        var generation = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    deinit {
        cancel()
    }

    @MainActor
    @discardableResult
    func start(_ operation: @escaping @MainActor @Sendable (_ generation: Int) async -> Void) -> Int {
        let generation = begin()
        store(Task { @MainActor in
            await operation(generation)
        })
        return generation
    }

    /// 只接受当前一轮的读取结果, 避免较早发出的慢请求覆盖新状态
    @MainActor
    func run<Value>(
        setRefreshing: @escaping @MainActor @Sendable (Bool) -> Void,
        operation: @escaping @MainActor @Sendable () async -> Value,
        commit: @escaping @MainActor @Sendable (Value) -> Void
    ) {
        setRefreshing(true)
        start { [self] generation in
            defer {
                finish(generation) {
                    setRefreshing(false)
                }
            }

            let value = await operation()
            guard canCommit(generation) else {
                return
            }

            commit(value)
        }
    }

    private func begin() -> Int {
        let (task, generation) = state.withLock {
            let task = $0.task
            $0.task = nil
            $0.generation += 1
            return (task, $0.generation)
        }
        // 先让旧结果失效再取消任务, 避免在持锁时触发取消回调
        task?.cancel()
        return generation
    }

    private func store(_ task: Task<Void, Never>) {
        state.withLock {
            $0.task = task
        }
    }

    func canCommit(_ generation: Int) -> Bool {
        !Task.isCancelled && state.withLock {
            generation == $0.generation
        }
    }

    @discardableResult
    private func finish(_ generation: Int) -> Bool {
        state.withLock {
            guard generation == $0.generation else {
                return false
            }

            $0.task = nil
            return true
        }
    }

    @MainActor
    @discardableResult
    func finish(_ generation: Int, onCurrentGeneration: () -> Void) -> Bool {
        let didFinish = finish(generation)
        if didFinish {
            onCurrentGeneration()
        }
        return didFinish
    }

    func cancel() {
        let task = state.withLock {
            let task = $0.task
            $0.task = nil
            $0.generation += 1
            return task
        }
        task?.cancel()
    }
}
