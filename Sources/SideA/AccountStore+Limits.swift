import Foundation
import SideACore
import SideAProtocol

extension AccountStore {
    func limitStep(_ id: String, _ hit: (limit: String, at: Double, sessions: [String], unsure: Bool)) -> LimitStep {
        // The endpoint can leave out a model's cap, so its answer wouldn't settle one the last reading didn't list.
        let settles = !hit.limit.hasPrefix("model:") || usage[id]?.windows.contains { $0.id == hit.limit } != false
        let canAsk = shouldReadUsage(id) && Date() >= (perAccount[id]?.backoffUntil ?? .distantPast)
        return LimitStep.next(at: hit.at, unsure: hit.unsure && settles, readAt: readAt[id]?.timeIntervalSince1970,
                              askedAt: perAccount[id]?.usageAt?.timeIntervalSince1970, reading: reading.contains(id), canAsk: canAsk)
    }

    /// Running Codex conversations whose last turn ended on the plan's limit, by when. `known` leaves out those whose
    /// account Side A can't name: with no reading to wait on, they are the user's to send on.
    func codexStops(known: Bool = false) -> [String: Double] {
        var found: [String: Double] = [:]
        for live in sessions.live where live.provider == .codex {
            guard let id = live.sessionID, let error = live.lastError, let at = error.at, CodexLimit.stopped(error.text) else { continue }
            if known, sessions.accountID(of: live, agent: .codex) == nil { continue }
            found[id] = at
        }
        return found
    }

    /// Those still under their limit.
    func codexLimits(now: Double) -> [String: SessionLimit] {
        var found: [String: SessionLimit] = [:]
        let stops = codexStops()
        for live in sessions.live where live.provider == .codex {
            guard let id = live.sessionID, let at = stops[id], let account = sessions.accountID(of: live, agent: .codex) else { continue }
            found[id] = CodexLimit.limit(account: account, usage: usage[account], read: readAt[account]?.timeIntervalSince1970, stoppedAt: at, now: now)
        }
        return found
    }

    /// Whether a session stopped on a limit is sent on when the limit lifts: the setting, unless the user held this one.
    func continues(_ session: String) -> Bool { config.continueStopped != false && !stoppedSessions.holds(session) }

    func setContinues(_ session: String, _ on: Bool) {
        stopped { $0.hold(session, !on) }
        remote.events?.liveChanged()
    }
}
