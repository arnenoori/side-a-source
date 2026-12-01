#if DEBUG
import Foundation
import SideAProtocol
import SideARemoteShared

/// `--call-stage <moment>` with `--demo --open-session <name>`: a demo call that goes to one moment and stays there, so
/// every state the call screen draws can be looked at and captured the same way before and after a change. With
/// `--hands-free` it takes the grant the phone asks for (a session that runs without asking: `--permissive`).
final class CallStage: CallTransport, CallHost {
    nonisolated deinit {}

    enum Moment: String, CaseIterable {
        case connecting, idle, you, voice, thinking, sending, queued, sent, read, failed, faceid, approval, question, muted, bluetooth,
             reconnecting, ended, dropped, microphone
    }

    let events: AsyncStream<CallTransportEvent>
    let updates: AsyncStream<CallUpdate>
    private let heard: AsyncStream<CallTransportEvent>.Continuation
    private let told: AsyncStream<CallUpdate>.Continuation
    private let moment: Moment
    private let session: SessionKey
    private weak var model: AppModel?
    private weak var call: CallModel?
    private var playing: Task<Void, Never>?
    private var handsFree = false

    static var requested: Moment? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--call-stage"), index + 1 < arguments.count else { return nil }
        return Moment(rawValue: arguments[index + 1])
    }

    static func connect(_ moment: Moment) -> @MainActor (CallModel, AppModel) -> () async -> Result<CallLine, CallEnd> {
        { call, model in
            if moment == .microphone { return { .failure(.microphone) } }
            let stage = CallStage(moment, session: call.sessionID, model: model, call: call)
            return { .success(CallLine(transport: stage, host: stage)) }
        }
    }

    private init(_ moment: Moment, session: SessionKey, model: AppModel, call: CallModel) {
        self.moment = moment; self.session = session; self.model = model; self.call = call
        (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self)
        (updates, told) = AsyncStream.makeStream(of: CallUpdate.self)
    }

    func start(exchange: @escaping @MainActor (String) async throws -> String) async throws {
        heard.yield(.connecting)
        // `--call-minimized`: the moment as the pill over the page shows it.
        if ProcessInfo.processInfo.arguments.contains("--call-minimized") {
            Task {
                try? await Task.sleep(for: .seconds(2))
                Calls.shared.showing = false
            }
        }
        _ = try await exchange("v=0 stage offer")
        playing = Task { [weak self] in await self?.play() }
    }

    func exchange(_ offer: String) async throws -> String {
        // Connecting stays connecting: the answer never comes.
        try await Task.sleep(for: moment == .connecting ? .seconds(3600) : .milliseconds(300))
        return "v=0 stage answer"
    }

    func exchange(_ offer: String, handsFree reason: String?) async throws -> CallAnswer {
        let sdp = try await exchange(offer)
        handsFree = reason != nil && DemoCall.grantsByDefault
        return CallAnswer(sdp: sdp, handsFree: handsFree)
    }

    func stopHandsFree() { handsFree = false }

    var takesHandsFree: Bool { DemoCall.grantsByDefault }

    func setMuted(_ muted: Bool) {}
    func setSpeaker(_ on: Bool) {}
    func sent(_ proposal: CallProposal, turn: String?) {}
    func discarded(_ proposal: CallProposal) { tell(proposal, .discarded) }
    func withdrawn(_ proposal: CallProposal) { tell(proposal, .withdrawn) }
    var takesRetry: Bool { true }
    func hangUp() async {}

    func end() async {
        playing?.cancel()
        heard.finish()
        told.finish()
    }

    private static let question = "What's it doing right now?"
    private static let instruction = "When it's done, have it run the full check and open a pull request."
    private static let proposal = CallProposal(id: "stage-proposal", text: "When you're done, run the full check, then open a pull request that says what changed.",
                                               delivery: .afterTurn)

    private var agent: String { model?.sessions.session(session)?.agent.title ?? AgentProvider.claude.title }

    private func play() async {
        heard.yield(.connected)
        switch moment {
        case .connecting, .microphone, .idle:
            return
        case .bluetooth:
            CallAudioRoute.shared.staged = CallAudioRoute.Device(id: "stage-headset", name: "AirPods Pro", kind: .bluetooth)
            CallAudioRoute.shared.refresh()
            // As picking the headset in the route menu does.
            if call?.speaker == true { call?.toggleSpeaker() }
        case .muted:
            call?.toggleMute()
        case .you:
            // Heard before it is transcribed, as on a call.
            heard.yield(.levels(CallLevels(you: 0.5, voice: 0)))
            line(.you, "What's it doing right", final: false)
            await speak(.you)
        case .voice:
            line(.you, Self.question)
            heard.yield(.levels(CallLevels(you: 0, voice: 0.5)))
            line(.voice, "It's editing Island.swift, then it builds the release", final: false)
            await speak(.voice)
        case .thinking:
            conversation()
            line(.you, Self.instruction)
        case .sending, .queued, .read:
            // Sending lasts a moment: it starts once the screen is up, for a recording to catch it.
            if moment == .sending, await !pause(1.5) { return }
            conversation()
            line(.you, Self.instruction)
            line(.voice, "Got it. I'll tell \(agent) to do that after this turn.")
            tell(Self.proposal, .proposed)
            guard moment != .sending else { return }
            await settle()
        case .sent, .failed:
            conversation()
            line(.you, Self.instruction)
            line(.voice, moment == .sent ? "Sent. \(agent) will see it after this turn." : "That didn't go through. Want me to try again?")
            var proposal = Self.proposal
            proposal.state = moment == .sent ? .sent : .failed
            if moment == .failed { proposal.reason = "\(agent)'s session stopped answering." }
            told.yield(CallUpdate(callID: "stage", sessionID: session, state: .live, proposal: proposal, handsFree: handsFree ? true : nil))
        case .faceid:
            line(.you, Self.instruction)
            line(.voice, "It's on your screen. Confirm it there and I'll send it.")
            tell(Self.proposal, .proposed)
        case .approval:
            waitOn(DemoData.ID.syncRequest, step: "Running swift test")
            line(.you, Self.question)
            if case .command(let command)? = call?.request?.action {
                line(.voice, "It wants to run \(RequestText.visible(command)). Allow or Deny is on your screen.")
            } else {
                line(.voice, "It's asking for your answer. Allow or Deny is on your screen.")
            }
        case .question:
            line(.you, "What's it waiting on?")
            line(.voice, "It's asking where the transcript cache should live. Its question is in the session.")
        case .reconnecting:
            conversation()
            model?.mac.state = .reconnecting(since: .now)
        case .ended:
            conversation()
            guard await pause(3) else { return }
            told.yield(CallUpdate(callID: "stage", sessionID: session, state: .ended, ended: .sleep))
        case .dropped:
            conversation()
            guard await pause(3) else { return }
            heard.yield(.ended(.dropped))
        }
    }

    /// The demo's command request on the session this call is about, as the Mac's list would bring it.
    private func waitOn(_ request: RequestID, step: String) {
        guard let model else { return }
        var sessions = model.sessions.sessions
        guard let index = sessions.firstIndex(where: { $0.id == session }) else { return }
        sessions[index].openRequests = [request]
        sessions[index].status = .waiting
        sessions[index].step = step
        model.sessions.replace(sessions, finished: [:])
    }

    private func pause(_ seconds: Double) async -> Bool {
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return false }
        return true
    }

    private func conversation() {
        line(.you, Self.question)
        line(.voice, "It's editing Island.swift. After that it builds the release.")
    }

    private func line(_ speaker: CallSpeaker, _ text: String, final: Bool = true) {
        heard.yield(.caption(CallCaption(id: UUID().uuidString, speaker: speaker, text: text, final: final)))
    }

    /// A voice that keeps talking, with levels as often as the transport sends them, as speech goes: syllables about five
    /// a second, each up at once and fading, some louder than others, and a breath every couple of seconds.
    private func speak(_ speaker: CallSpeaker) async {
        var step = 0
        while !Task.isCancelled {
            let syllable = step / 3
            let peak = 0.45 + 0.5 * abs(sin(Double(syllable) * 2.3))
            let level = syllable % 11 == 10 ? 0.03 : Float(peak * [1, 0.5, 0.15][step % 3])
            heard.yield(.levels(speaker == .you ? CallLevels(you: level, voice: 0) : CallLevels(you: 0, voice: level)))
            step += 1
            do { try await Task.sleep(for: .milliseconds(66)) } catch { return }
        }
    }

    private func tell(_ proposal: CallProposal, _ state: CallProposalState) {
        var proposal = proposal
        proposal.state = state
        proposal.handsFree = handsFree ? true : nil
        told.yield(CallUpdate(callID: "stage", sessionID: session, state: .live, proposal: proposal, handsFree: handsFree ? true : nil))
    }

    /// The hands-free reply as the demo's reply path settles it: in the Mac's queue, then read when `read` is asked for.
    private func settle() async {
        for _ in 0..<100 where call?.handoffState != .queued && call?.handoffState != .sent {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
        guard let model else { return }
        var queued = (model.sessions.session(session)?.queued ?? []).filter { $0.id != Self.proposal.id }
        queued.append(QueuedReply(id: Self.proposal.id, text: Self.proposal.text))
        model.sessions.setQueued(queued, for: session)
        tell(Self.proposal, .queued)
        guard moment == .read else { return }
        do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
        model.sessions.setQueued(queued.filter { $0.id != Self.proposal.id }, for: session)
        if let turn = call?.handoff?.turn { model.transcripts.mark(turn, in: session, .read) }
        tell(Self.proposal, .read)
    }
}
#endif
