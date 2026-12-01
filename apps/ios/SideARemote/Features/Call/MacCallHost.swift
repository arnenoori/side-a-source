import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

/// The Mac's side of a live call, over Remote. It starts the call with the phone's offer, renews its lease, hears
/// `call.update` from the events socket (and reads the call back after a reconnect, since the Mac never replays one),
/// and tells the Mac what each proposal became once the reply it was sent as has settled.
final class MacCallHost: CallHost {
    nonisolated deinit {}

    let updates: AsyncStream<CallUpdate>
    private let told: AsyncStream<CallUpdate>.Continuation
    let session: SessionKey
    private let tools: MacTools
    private weak var link: LiveLink?
    /// The lease is renewed this often, out of its length; tests run it in milliseconds.
    private let renewEvery: (Double) -> Duration
    private let startKey = UUID().uuidString.lowercased()
    private let endKey = UUID().uuidString.lowercased()

    private(set) var callID: String?
    private var leaseSeconds = Double(CallRoute.leaseSeconds)
    private var renewal: Task<Void, Never>?
    /// The start's own update can come over the socket before the start's answer names the call.
    private var early: CallUpdate?
    private var delivered: CallUpdate?
    /// The socket's latest, which every state of the link carries again: heard once, so an older one never comes back
    /// over what an answer or a read-back said since.
    private var socket: CallUpdate?
    /// Proposals sent, until their replies settle, by the reply's bubble.
    private var sending: [String: CallProposal] = [:]
    private var answering: Task<Void, Never>?
    private var over = false

    init(session: SessionKey, tools: MacTools, link: LiveLink?, renewEvery: @escaping (Double) -> Duration = { .seconds($0 / 3) }) {
        self.session = session; self.tools = tools; self.link = link; self.renewEvery = renewEvery
        (updates, told) = AsyncStream.makeStream(of: CallUpdate.self)
        link?.call = self
        link?.flights.onSettled = { [weak self] turn, settled in self?.settled(turn, settled) }
    }

    var takesHandsFree: Bool { tools.can(.callHandsFree) }

    func exchange(_ offer: String) async throws -> String { try await exchange(offer, handsFree: nil).sdp }

    func exchange(_ offer: String, handsFree reason: String?) async throws -> CallAnswer {
        let started: CallStarted
        let asked = ContinuousClock.now
        guard !over else { throw CancellationError() }
        // Its own task, so ending the call while it connects can't abort the request: the Mac may start the call all the
        // same, and only its answer names the call the `over` check below hangs up.
        let start = Task { [tools, session, startKey] in try await tools.startCall(session, offer: offer, key: startKey, handsFree: reason) }
        do { started = try await start.value } catch {
            guard let trouble = CallTrouble.host(error) else { throw CancellationError() }
            throw CallEnd.trouble(trouble)
        }
        RemoteLog.log(.sync, "call start answered in \((ContinuousClock.now - asked).formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))")
        callID = started.callID
        leaseSeconds = Double(started.leaseSeconds)
        guard !over else {
            // Hung up while the Mac was starting it: the Mac would otherwise keep it until the lease lapsed.
            await hangUpAtMac(started.callID)
            throw CancellationError()
        }
        RemoteLog.log(.sync, "call \(started.callID.suffix(6)) started on \(session.prefix(8))")
        if let early, early.callID == started.callID { heard(early) }
        early = nil
        renewal = Task { [weak self] in await self?.renewing() }
        return CallAnswer(sdp: started.sdp, handsFree: started.handsFree == true)
    }

    /// The Mac ends the grant at once and says so on the socket too. Its answer is heard only while it names the proposal
    /// on the card, so it never takes the card back from a newer one the socket brought meanwhile.
    func stopHandsFree() {
        guard !over, let callID else { return }
        let key = UUID().uuidString.lowercased()
        Task { [weak self, tools, session] in
            do {
                let update = try await tools.stopHandsFree(session, callID, key: key)
                guard let self, update.proposal?.id == delivered?.proposal?.id else { return }
                heard(update)
            } catch {
                RemoteLog.log(.sync, "call \(callID.suffix(6)) hands-free not turned off at the Mac: \(MacTools.message(error))")
                await self?.readBack()
            }
        }
    }

    func sent(_ proposal: CallProposal, turn: String?) {
        // Without a bubble to follow, the Mac finds the reply in its own record of replies and calls it sent there.
        guard let turn else { return }
        sending[turn] = proposal
    }

    func discarded(_ proposal: CallProposal) { answer(proposal, CallProposalAck(outcome: .discarded)) }

    func withdrawn(_ proposal: CallProposal) { answer(proposal, CallProposalAck(outcome: .withdrawn)) }

    /// The Mac takes `sent` after this phone's own `failed` for the same proposal.
    var takesRetry: Bool { true }

    func hangUp() async {
        guard !over else { return }
        over = true
        renewal?.cancel()
        told.finish()
        if link?.call === self {
            link?.call = nil
            link?.flights.onSettled = nil
        }
        // A call the Mac already ended needs no hang-up.
        guard let callID, delivered?.state != .ended else { return }
        await hangUpAtMac(callID)
    }

    /// From the link, with each state: the latest `call.update`, and whether the events socket just came back.
    func observe(_ state: RemoteState, reconnected: Bool) {
        if let update = state.call, update != socket {
            socket = update
            heard(update)
        }
        if reconnected, callID != nil { Task { await readBack() } }
    }

    /// One reply settled; the one a proposal went as is acknowledged under its key, with its delivery, or as failed with
    /// the reply route's code.
    func settled(_ turn: String, _ settled: ReplySettled) {
        guard let proposal = sending.removeValue(forKey: turn) else { return }
        switch settled {
        case .delivered(let key, let delivery): answer(proposal, CallProposalAck(outcome: .sent, item: CallSentItem(key: key, delivery: delivery)))
        case .unsent(let reason, let code): answer(proposal, CallProposalAck(outcome: .failed, reason: code?.rawValue ?? reason))
        }
    }

    private func heard(_ update: CallUpdate) {
        guard !over, update.sessionID == session else { return }
        guard let callID else { return early = update }
        guard update.callID == callID, update != delivered else { return }
        delivered = update
        told.yield(update)
    }

    /// One at a time, in order: a Take Back's `withdrawn` must not reach the Mac before the `sent` it follows, which
    /// would read as the reply never having gone.
    private func answer(_ proposal: CallProposal, _ ack: CallProposalAck) {
        guard !over, let callID else { return }
        let key = UUID().uuidString.lowercased()
        let before = answering
        answering = Task { [weak self, tools, session] in
            await before?.value
            do {
                let update = try await tools.answerProposal(session, callID, proposal.id, ack, key: key)
                self?.answered(update, for: proposal.id)
            } catch {
                // `call_proposal_gone`: the Mac moved on (a newer turn, or it settled it itself), and says where it is now.
                RemoteLog.log(.sync, "call proposal \(proposal.id.suffix(6)) \(ack.outcome.rawValue) not taken: \(MacTools.message(error))")
                await self?.readBack()
            }
        }
    }

    /// Nothing orders an answer against the socket, so the answer's own proposal can come back after the socket has
    /// already brought the next one; the card stays on the next.
    func answered(_ update: CallUpdate, for proposalID: String) {
        guard update.proposal?.id != proposalID || (delivered?.proposal?.id ?? proposalID) == proposalID else { return }
        heard(update)
    }

    private func readBack() async {
        guard !over, callID != nil else { return }
        do { heard(try await tools.readCall(session)) } catch {
            RemoteLog.log(.sync, "call not read back: \(MacTools.message(error))")
        }
    }

    /// Audio never runs on with no broker behind it: a Mac that stops answering for a whole lease has ended the call too.
    private func renewing() async {
        var answered = ContinuousClock.now
        while !over, !Task.isCancelled, let callID {
            try? await Task.sleep(for: renewEvery(leaseSeconds))
            guard !over, !Task.isCancelled else { return }
            do {
                let lease = try await tools.renewCall(session, callID)
                answered = .now
                leaseSeconds = Double(lease.leaseSeconds)
                if lease.state == .ended { await readBack() }
            } catch let failure as RemoteFailure where [.callNotFound, .callNotOwner].contains(failure.error.code) {
                await readBack()
                return lost(.leaseLapsed)
            } catch {
                if ContinuousClock.now - answered >= .seconds(leaseSeconds) { return lost(.leaseLapsed) }
            }
        }
    }

    /// The end the Mac would have sent, had it been reachable to send it.
    private func lost(_ reason: CallEndReason) {
        guard let callID, delivered?.state != .ended else { return }
        heard(CallUpdate(callID: callID, sessionID: session, state: .ended, proposal: delivered?.proposal, ended: reason))
    }

    private func hangUpAtMac(_ callID: String) async {
        do { try await tools.endCall(session, callID, key: endKey) } catch {
            RemoteLog.log(.sync, "call \(callID.suffix(6)) hang-up not sent: \(MacTools.message(error))")
        }
    }
}

extension CallLine {
    /// The Mac's broker and this phone's WebKit audio. Nil from a Mac without calls, or one this phone isn't linked to.
    static func live(for call: CallModel, on model: AppModel) -> CallLine? {
        guard model.tools.isLive, model.tools.can(.call), let link = model.link else { return nil }
        return CallLine(transport: WebCallTransport(), host: MacCallHost(session: call.sessionID, tools: model.tools, link: link))
    }
}
