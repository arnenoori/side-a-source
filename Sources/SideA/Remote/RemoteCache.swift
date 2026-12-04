import Foundation

/// Completed values and in-flight runs are separate, so revalidation never makes a stale reader wait.
actor RemoteCache {
    private struct Entry { let value: any Sendable; let at: Date; let generation: Int }
    private struct Pending { let task: Task<any Sendable, Error>; let generation: Int; let serial: Int }
    private var entries: [String: Entry] = [:]
    private var pending: [String: Pending] = [:]
    private var serial = 0
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    func value<T: Sendable>(_ key: String, ttl: TimeInterval, staleTTL: TimeInterval = 0, generation: Int = 0,
                            _ make: @escaping @Sendable () async throws -> T) async throws -> T {
        if let entry = entries[key], entry.generation == generation, let value = entry.value as? T {
            let age = now().timeIntervalSince(entry.at)
            if age < ttl { return value }
            if staleTTL > 0, age < ttl + staleTTL {
                let run = start(key, generation: generation, make)
                Task { _ = try? await finish(key, run: run) }
                return value
            }
        }
        guard let value = try await finish(key, run: start(key, generation: generation, make)) as? T else { throw CancellationError() }
        return value
    }

    private func start<T: Sendable>(_ key: String, generation: Int, _ make: @escaping @Sendable () async throws -> T) -> Pending {
        if let run = pending[key], run.generation == generation { return run }
        serial += 1
        let run = Pending(task: Task { try await make() }, generation: generation, serial: serial)
        pending[key] = run
        if entries.count > 64 {
            let cutoff = now().addingTimeInterval(-3600)
            entries = entries.filter { $0.value.at > cutoff }
        }
        return run
    }

    private func finish(_ key: String, run: Pending) async throws -> any Sendable {
        do {
            let value = try await run.task.value
            if pending[key]?.serial == run.serial {
                entries[key] = Entry(value: value, at: now(), generation: run.generation)
                pending[key] = nil
            }
            return value
        } catch {
            if pending[key]?.serial == run.serial { pending[key] = nil }
            throw error
        }
    }

    func peek<T: Sendable>(_ key: String, as: T.Type) -> T? { entries[key]?.value as? T }
    func remove(_ key: String) { entries[key] = nil; pending[key] = nil }
    func remove(prefix: String) {
        for key in Set(entries.keys).union(pending.keys) where key.hasPrefix(prefix) { remove(key) }
    }
    func clear() { entries = [:]; pending = [:] }
}
