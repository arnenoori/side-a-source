import Foundation
import SideACore
import SideAProtocol

/// Client delegation: the voice hands work to the Mac with no task text, the Mac's delegate reads what was said and
/// decides, the broker carries the decision out and answers that delegation with what the voice says next.
extension CallBroker {
    /// What the voice says when no delegate could decide. Nothing was done, so asking again is safe.
    static let again = "That didn't come through. Ask the user to say it again. Nothing was sent."

    func delegate(_ delegation: LiveDelegation, _ call: Call) {
        // Seen before, whatever became of it: never decided twice.
        guard call.ledger.begin(delegation.id) else { return }
        call.rounds += 1
        guard call.rounds <= LiveCallBudget.roundsPerCall else { return answer(call, delegation: delegation.id, Self.spent.spoken) }
        Task { [weak self] in await self?.decide(delegation, call) }
    }

    private func decide(_ delegation: LiveDelegation, _ call: Call) async {
        let asked = ContinuousClock.now
        // OpenAI sends the caller's last words just before the delegation; should they lag, they get a moment, no more.
        let steps = Int(timing.words / 0.05)
        for _ in 0..<steps where call.state == .live && !call.conversation.covers(delegation.offset) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard call.state == .live else { return }
        guard let session = sources.session(call.session) else {
            return answer(call, delegation: delegation.id, "The session has ended, so nothing can be sent. Tell the user.")
        }
        let digest = LiveCallDigest.make(await sources.transcript(call.session))
        let ask = CallDelegateAsk(context: Self.context(session, digest: digest), conversation: call.conversation,
                                  instruction: (call.proposals.pending ?? call.proposals.last)?.wire)
        guard let decided = await decision(ask, call), call.state == .live else {
            return answer(call, delegation: delegation.id, Self.again)
        }
        let reply = await execute(decided.decision, call, asker: delegation.id)
        log("call \(call.id.suffix(6)) delegation answered by \(decided.by): \(decided.decision.name), \(Self.milliseconds(since: asked)) ms after it was asked")
        answer(call, delegation: delegation.id, reply.spoken)
    }

    /// The first delegate's decision. One that fails twice in a row is passed over for the rest of the call (and a Claude
    /// one sits out new calls for a while); the caller is asked to say it again either way, since nothing was done.
    private func decision(_ ask: CallDelegateAsk, _ call: Call) async -> (decision: CallDecision, by: String)? {
        guard let delegate = call.delegates.first else { return nil }
        let started = ContinuousClock.now
        do throws(CallDelegateFailure) {
            let decision = try await delegate.decide(ask)
            call.strikes = 0
            log("call \(call.id.suffix(6)) \(delegate.name) decided in \(Self.milliseconds(since: started)) ms")
            return (decision, delegate.name)
        } catch {
            call.strikes += 1
            log("call \(call.id.suffix(6)) \(delegate.name) gave no decision (\(error.logName)) after \(Self.milliseconds(since: started)) ms")
            if call.strikes >= 2, call.delegates.first?.name == delegate.name {
                call.delegates.removeFirst()
                call.strikes = 0
                if delegate is ClaudeCallDelegate { claudeBenched = Date() }
                log("call \(call.id.suffix(6)) passes from \(delegate.name) to \(call.delegates.first?.name ?? "nobody")")
            }
            return nil
        }
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}
