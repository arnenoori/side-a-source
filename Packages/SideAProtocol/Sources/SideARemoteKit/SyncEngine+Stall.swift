import Foundation
import SideAProtocol

/// A Mac with `ping` says when it is stuck instead of leaving the phone to guess from silence: a 503 `busy`, or a ping
/// carrying `stall`. Until a ping comes back without one it reads Not Responding: up, so no offline, no other path and
/// no pairing again, and nothing in the outbox goes, since the Mac would only refuse it. It is pinged every
/// `Retry-After` meanwhile, and the outbox goes once it runs, each item under its own key.
extension SyncEngine {
    func watchStalls() {
        client.stalls.changed = { [weak self] in Task { await self?.stallChanged() } }
    }

    /// Brings the state in line with what the Mac last said. Called by whoever heard it, and again by the notice after:
    /// the second call changes nothing.
    func stallChanged() {
        let stall = client.stalls.stall
        let before = stored.stall
        guard stall != before else { return }
        stored.stall = stall
        if let stall {
            if before == nil { KitLog.log(.sync, "\(endpoint.name) is stuck: \(stall.what.rawValue) for \(stall.seconds) s") }
            cause = .notResponding
            if case .offline(let retryAt, let reason, let was) = stored.connection, was != .notResponding {
                set(.offline(retryAt: retryAt, reason: reason, cause: .notResponding))
            }
            publish()
            Task { await self.watchStall() }
            return
        }
        KitLog.log(.sync, client.stalls.endedRunning ? "\(endpoint.name) runs again" : "\(endpoint.name) went quiet while stuck")
        if cause == .notResponding { cause = .unknown }
        if case .offline(let retryAt, let reason, .notResponding) = stored.connection { set(.offline(retryAt: retryAt, reason: reason)) }
        publish()
        if stored.connection.isLive { Task { await self.drain() } }
    }

    /// Pings until the stall ends. One that ends in an answer reconnects at once rather than after the backoff.
    func watchStall() async {
        guard client.stalls.claimWatch() else { return }
        defer { client.stalls.releaseWatch() }
        while client.stalls.stall != nil, stored.connection != .idle, !stored.connection.isTerminal {
            try? await Task.sleep(for: .seconds(client.stalls.retryAfter ?? timing.stallRecheck))
            guard client.stalls.stall != nil, !Task.isCancelled else { return }
            await pingMac()
            if client.stalls.stall == nil, client.stalls.endedRunning, !stored.connection.isLive { reconnectNow() }
        }
    }

    /// Asks `ping`; what it says lands in `client.stalls`, and from there in the state. Nil when it went unanswered.
    @discardableResult func pingMac() async -> Ping? {
        do {
            let ping = try await client.ping(within: timing.pingWithin)
            stallChanged()
            return ping
        } catch {
            KitLog.log(.sync, "ping failed: \(KitLog.describe(error))")
            client.stalls.heard(.unknown)
            stallChanged()
            return nil
        }
    }
}
