import SideAProtocol
import SideARemoteShared
import SwiftUI

/// Quit Idle, from two places that mean two things. The idle sessions row quits exactly the sessions it lists, and its
/// question counts those, so it never names a number the row doesn't show nor quits a pinned or snoozed session it
/// doesn't list. The Mac's page asks the Mac to quit by the Mac's own rule, and says what that takes.
extension SessionActions {
    static let quitIdleKey = "quit-idle"
    static let idleMinutes = 30

    /// A Quit Idle waiting on its answer, for one Mac's sessions. One a row asked opens from that row; any other, from the page.
    struct QuitIdleAsk: Identifiable {
        enum Scope: Equatable {
            /// The sessions a row lists that quit as idle, by id, and how many it lists.
            case listed([SessionKey], of: Int)
            /// What the Mac's rule takes, as this phone sees it, and how many of those are pinned or snoozed.
            case mac(count: Int, pinned: Int, snoozed: Int)
        }

        let scope: Scope
        let mac: String
        let fromRow: Bool
        var id: String { mac }

        var title: String {
            switch scope {
            case .listed(let quit, let listed) where quit.count < listed:
                Formatting.inflected("Quit \(quit.count) of ^[\(listed) idle session](inflect: true)?")
            case .listed(let quit, _): Formatting.inflected("Quit ^[\(quit.count) idle session](inflect: true)?")
            case .mac(let count, _, _): Formatting.inflected("Quit ^[\(count) idle session](inflect: true)?")
            }
        }

        /// What the title alone would leave out: on a row, why some it lists stay; on the Mac's page, its rule.
        var message: String? {
            switch scope {
            case .listed(let quit, let listed): quit.count < listed ? "Stopped sessions, sessions with a background job and automated runs keep running." : nil
            case .mac(_, let pinned, let snoozed):
                ["Sessions idle for \(SessionActions.idleMinutes) minutes or more", Self.including(pinned: pinned, snoozed: snoozed)]
                    .compactMap { $0 }.joined(separator: ", ") + "."
            }
        }

        private static func including(pinned: Int, snoozed: Int) -> String? {
            let parts = [pinned > 0 ? "\(pinned) pinned" : nil, snoozed > 0 ? "\(snoozed) snoozed" : nil].compactMap { $0 }
            return parts.isEmpty ? nil : "including " + parts.joined(separator: " and ")
        }
    }

    /// What Quit Idle quits, as the Mac's rule (`SessionCommands.quitsAsIdle`) reads on the wire: idle, or finished and not
    /// yet seen (idle on the Mac), for at least `minutes`; not an automated run, which the Mac won't quit; and without a
    /// background job, which the Mac leaves running. A stopped session (`unknown`) isn't idle to the Mac either. With no
    /// `minutes`, no age is asked: the Mac's clock may run ahead of this one.
    static func quitsAsIdle(_ session: RemoteSession, olderThan minutes: Int = idleMinutes, now: Date = .now) -> Bool {
        guard [.idle, .finished].contains(session.status), !session.headless, (session.backgroundTasks ?? 0) == 0 else { return false }
        guard minutes > 0 else { return true }
        return session.statusAt.map { now.timeIntervalSince1970 - $0 >= Double(minutes * 60) } ?? false
    }

    /// A row's: those of the sessions it lists that quit as idle, however long they have been; nil when none do.
    static func quitIdleScope(listed: [RemoteSession], now: Date = .now) -> QuitIdleAsk.Scope? {
        let quit = listed.filter { quitsAsIdle($0, olderThan: 0, now: now) }.map(\.id)
        return quit.isEmpty ? nil : .listed(quit, of: listed.count)
    }

    /// The Mac page's: every session the Mac's rule takes, pinned and snoozed ones as much as any; nil when none.
    static func quitIdleScope(mac sessions: [RemoteSession], pinned: (RemoteSession) -> Bool, snoozed: (RemoteSession) -> Bool,
                              now: Date = .now) -> QuitIdleAsk.Scope? {
        let quit = sessions.filter { quitsAsIdle($0, now: now) }
        return quit.isEmpty ? nil : .mac(count: quit.count, pinned: quit.filter(pinned).count, snoozed: quit.filter(snoozed).count)
    }

    func requestQuitIdle(_ scope: QuitIdleAsk.Scope, fromRow: Bool = false) {
        quittingIdle = QuitIdleAsk(scope: scope, mac: model?.macID ?? "", fromRow: fromRow)
    }

    /// Quits `sessions` one at a time, each through its own Quit, after checking it in `current` as the Mac checks its own
    /// list before each goes: one that went to work since the question, or went, stays. Every one is tried; a cancel stops
    /// the rest. Returns those quit and the first failure.
    static func quitEach(_ sessions: [SessionKey], current: (SessionKey) -> RemoteSession?,
                         quit: (SessionKey) async throws -> Void) async -> (quit: [SessionKey], failure: Error?) {
        var done: [SessionKey] = []
        var failure: Error?
        for id in sessions {
            guard let now = current(id), quitsAsIdle(now, olderThan: 0) else { continue }
            do {
                try await quit(id)
                done.append(id)
            } catch ToolError.cancelled {
                return (done, failure ?? ToolError.cancelled)
            } catch {
                failure = failure ?? error
            }
        }
        return (done, failure)
    }

    static func quitIdleDone(_ count: Int) -> String { Formatting.inflected("Quit ^[\(count) idle session](inflect: true)") }
}
