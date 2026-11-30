import Foundation
import SideACore
import SideAProtocol

/// Client delegation: the voice hands work to the Mac with no task text, the Mac's delegate reads what was said and
/// decides, the broker carries the decision out and answers that delegation with what the voice says next.
///
/// Nothing is said for the caller before there is a decision. The session asks OpenAI to wait 800 ms before the voice
/// acknowledges a delegation on its own, and the broker's hold cancels that acknowledgement as soon as the delegation
/// comes; a decision in within `Timing.filler` is the first thing the voice says, and past that the voice says a short
/// "one moment" that promises nothing.
extension CallBroker {
    /// What the voice says when no delegate could decide. Nothing was done, so asking again is safe.
    static let again = "That didn't come through. Ask the user to say it again. Nothing was sent."
    /// For a decision that takes longer than a breath.
    static let moment = "Still working out what the user asked. Say only a brief \"one moment\", nothing about what will happen."

    func delegate(_ delegation: LiveDelegation, _ call: Call) {
        // Seen before, whatever became of it: never decided twice.
        guard call.ledger.begin(delegation.id) else { return }
        call.rounds += 1
        guard call.rounds <= LiveCallBudget.roundsPerCall else { return answer(call, delegation: delegation.id, Self.spent.spoken) }
        call.deciding.insert(delegation.id)
        say(call, [.hold(delegationID: delegation.id)])
        let filler = Task { [weak self, wait = timing.filler] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled, call.state == .live, call.deciding.contains(delegation.id) else { return }
            self.say(call, [.commentary(Self.moment)])
        }
        Task { [weak self] in
            await self?.decide(delegation, call)
            filler.cancel()
        }
    }

    private func decide(_ delegation: LiveDelegation, _ call: Call) async {
        let asked = ContinuousClock.now
        // The transcript is read while the caller's last words may still be on their way: neither waits for the other.
        let reading = Task { [sources] in await sources.transcript(call.session) }
        await call.listen(through: delegation.offset, for: timing.words)
        guard call.state == .live else { return reading.cancel() }
        guard let session = sources.session(call.session) else {
            reading.cancel()
            return answer(call, delegation: delegation.id, "The session has ended, so nothing can be sent. Tell the user.")
        }
        let digest = LiveCallDigest.make(await reading.value)
        let ask = CallDelegateAsk(context: Self.context(session, digest: digest), conversation: call.conversation,
                                  instruction: (call.proposals.pending ?? call.proposals.last)?.wire)
        guard let decided = await decision(ask, call), call.state == .live else {
            return answer(call, delegation: delegation.id, Self.again)
        }
        let reply = await execute(decided.decision, call, asker: delegation.id)
        log("call \(call.id.suffix(6)) delegation answered by \(decided.by): \(decided.decision.name), \(Self.milliseconds(since: asked)) ms after it was asked")
        answer(call, delegation: delegation.id, reply.spoken)
    }

    /// The first delegate that decides, in order: Claude, then OpenAI's delegated model for the same request when Claude
    /// fails or passes its ceiling. Claude failing twice in a row is passed over for the rest of the call and sits out new
    /// calls for a while. With no decision at all, the caller is asked to say it again, since nothing was done.
    private func decision(_ ask: CallDelegateAsk, _ call: Call) async -> (decision: CallDecision, by: String)? {
        for delegate in call.delegates {
            let started = ContinuousClock.now
            do throws(CallDelegateFailure) {
                let decision = try await delegate.decide(ask)
                if delegate.name == call.delegates.first?.name { call.strikes = 0 }
                log("call \(call.id.suffix(6)) \(delegate.name) decided in \(Self.milliseconds(since: started)) ms")
                return (decision, delegate.name)
            } catch {
                log("call \(call.id.suffix(6)) \(delegate.name) gave no decision (\(error.logName)) after \(Self.milliseconds(since: started)) ms")
                guard call.state == .live else { return nil }
                strike(delegate, call)
            }
        }
        return nil
    }

    private func strike(_ delegate: any CallDelegate, _ call: Call) {
        guard call.delegates.count > 1, call.delegates.first?.name == delegate.name else { return }
        call.strikes += 1
        guard call.strikes >= 2 else { return }
        call.delegates.removeFirst()
        call.strikes = 0
        delegate.close()
        if delegate is ClaudeCallDelegate { claudeBenched = Date() }
        log("call \(call.id.suffix(6)) passes from \(delegate.name) to \(call.delegates.first?.name ?? "nobody")")
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}

extension CallBroker.Call {
    /// Returns once the caller's words up to `offset` are in, or after `seconds` without them, or when the call ends.
    /// OpenAI sends the last words about 13 ms before the delegation, so this rarely waits at all.
    func listen(through offset: Int?, for seconds: Double) async {
        guard state == .live, !conversation.covers(offset) else { return }
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.listening.removeValue(forKey: id)?.done.resume()
        }
        await withCheckedContinuation { listening[id] = (offset, $0) }
        timer.cancel()
    }

    func heardMore() {
        for (id, waiter) in listening where conversation.covers(waiter.offset) { listening.removeValue(forKey: id)?.done.resume() }
    }

    func heardAll() {
        let waiters = listening.values
        listening = [:]
        for waiter in waiters { waiter.done.resume() }
    }
}
