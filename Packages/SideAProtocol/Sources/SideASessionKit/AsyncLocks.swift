public actor AsyncSemaphore {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int) {
        precondition(limit > 0)
        free = limit
    }

    public func withPermit<T: Sendable>(_ work: @Sendable () async throws -> T) async rethrows -> T {
        if free > 0 { free -= 1 } else {
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            // Transfer ownership before resuming a waiter so a new arrival cannot jump the queue.
            if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
        }
        return try await work()
    }
}

@MainActor public final class KeyedAsyncLock<Key: Hashable> {
    private var waiting: [Key: [CheckedContinuation<Void, Never>]] = [:]

    public init() {}

    public func withLock<T>(for key: Key, _ work: () async throws -> T) async rethrows -> T {
        await acquire(for: key)
        defer { release(for: key) }
        return try await work()
    }

    public func isLocked(for key: Key) -> Bool { waiting[key] != nil }

    public func waitingCount(for key: Key) -> Int? { waiting[key]?.count }

    // Split acquisition supports callers whose lock lifetime spans existing API boundaries.
    public func acquire(for key: Key) async {
        if waiting[key] == nil { waiting[key] = []; return }
        await withCheckedContinuation { waiting[key, default: []].append($0) }
    }

    public func release(for key: Key) {
        guard var queue = waiting[key], !queue.isEmpty else { waiting[key] = nil; return }
        let next = queue.removeFirst()
        waiting[key] = queue
        next.resume()
    }
}
