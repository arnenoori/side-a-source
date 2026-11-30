import Foundation
import os

/// Signpost intervals around bridge calls and remote routes, for Instruments, and one persisted log line for any that
/// took a second or more, which `scripts/perf-summary.py` reads back. Names only: a bridge command's first word, a route's
/// pattern. Never arguments, ids or bodies.
enum Perf {
    static let subsystem = "com.arnenoori.sidea"
    static let signposter = OSSignposter(subsystem: subsystem, category: "perf")
    static let log = Logger(subsystem: subsystem, category: "perf")
    static let slow: Duration = .seconds(1)

    private static let open = OSAllocatedUnfairLock(initialState: [UInt64: String]())
    private static let counter = OSAllocatedUnfairLock(initialState: UInt64(0))

    static var inFlight: [String] { open.withLock { Array($0.values).sorted() } }

    static func bridge<T>(_ command: String, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async rethrows -> T {
        let id = signposter.makeSignpostID()
        let state = signposter.beginInterval("bridge", id: id, "\(command, privacy: .public)")
        defer { signposter.endInterval("bridge", state) }
        return try await timed("bridge \(command)", body)
    }

    static func route<T>(_ name: String, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async rethrows -> T {
        let id = signposter.makeSignpostID()
        let state = signposter.beginInterval("route", id: id, "\(name, privacy: .public)")
        defer { signposter.endInterval("route", state) }
        return try await timed("route \(name)", body)
    }

    /// A step of starting a session: the launcher, the wait for the Mac to list it.
    static func start<T, Failure: Error>(_ step: String, isolation: isolated (any Actor)? = #isolation, _ body: () async throws(Failure) -> T) async throws(Failure) -> T {
        let id = signposter.makeSignpostID()
        let state = signposter.beginInterval("start", id: id, "\(step, privacy: .public)")
        let began = SuspendingClock.now
        defer {
            signposter.endInterval("start", state)
            took("start", step, began.duration(to: .now))
        }
        return try await body()
    }

    /// One persisted line for an interval that is worth having every time, however short: `perf-summary.py` reads it.
    static func took(_ kind: String, _ name: String, _ duration: Duration) {
        log.notice("took: \(kind, privacy: .public) \(name, privacy: .public) \(milliseconds(duration), privacy: .public) ms")
    }

    private static func timed<T>(_ name: String, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async rethrows -> T {
        let key = counter.withLock { $0 += 1; return $0 }
        open.withLock { $0[key] = name }
        let start = SuspendingClock.now
        defer {
            open.withLock { $0[key] = nil }
            let took = start.duration(to: .now)
            if took >= slow { log.notice("slow: \(name, privacy: .public) \(milliseconds(took), privacy: .public) ms") }
        }
        return try await body()
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}
