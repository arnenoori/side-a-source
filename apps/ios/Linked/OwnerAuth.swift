import Foundation
import LocalAuthentication
import SideARemoteShared

enum OwnerAuth {
    static let grace: TimeInterval = 5 * 60
    nonisolated(unsafe) private static var confirmedAt: Date?
    /// Bumped each time the app is left, so a check that was still up then counts for nothing.
    nonisolated(unsafe) private static var visits = 0
    private static let lock = NSLock()
    /// The app's own Face ID as it comes back. iOS cancels one of two prompts at once, so any other check waits for it.
    @MainActor static var opening: Task<Void, Never>?

    static func confirm(reason: String, grace: TimeInterval = grace) async -> Bool {
        await opening?.value
        // Given up meanwhile, or turned away at the app's lock: a question now would come up over nothing.
        guard !Task.isCancelled, !DeviceKeys.appLocked else { return false }
        let (held, visit) = lock.withLock { () -> (Bool, Int) in
            guard let at = confirmedAt, Date.now.timeIntervalSince(at) < grace else { return (false, visits) }
            confirmedAt = .now
            return (true, visits)
        }
        if held { return true }
        let context = LAContext()
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else { return false }
        } catch {
            RemoteLog.log(.app, "owner check declined: \((error as NSError).code)")
            return false
        }
        return lock.withLock {
            guard visit == visits else { return false }
            confirmedAt = .now
            return true
        }
    }

    /// The person just passed the app's own Face ID.
    static func passed() { lock.withLock { confirmedAt = .now } }

    /// The app went to the background, which locking the phone does too: the next check asks, however recent the last.
    static func left() { lock.withLock { confirmedAt = nil; visits += 1 } }

    static func expire() {
        lock.withLock { confirmedAt = nil }
        DeviceKeys.expire()
    }
}

/// Whether the phone is locked, which an extension can't ask UIKit: a file protected `.complete` can't be read then.
enum DeviceLock {
    private static var probe: URL? { SharedStorage.container?.appendingPathComponent("Library/lock-probe") }

    static func prepare() {
        guard let probe, !FileManager.default.fileExists(atPath: probe.path) else { return }
        try? Data("1".utf8).write(to: probe, options: [.completeFileProtection])
    }

    /// No probe yet counts as locked, so the check asks rather than assumes.
    static var isLocked: Bool {
        guard let probe else { return true }
        return (try? Data(contentsOf: probe)) == nil
    }
}
