import Foundation
import SideAProtocol
import SideARemoteShared

/// `--demo`'s call, scripted: it plays the voice model (levels and captions) and the Mac (a proposal, then what the
/// agent did with it). The phone sends the proposal hands-free through the demo's own reply path; on a session whose
/// replies need Face ID it waits on the card for Send, unless the call took the hands-free grant (`--hands-free`, with
/// `--permissive` for a session that runs without asking).
final class DemoCall: CallTransport, CallHost {
    nonisolated deinit {}

    let events: AsyncStream<CallTransportEvent>
    let updates: AsyncStream<CallUpdate>
    private let heard: AsyncStream<CallTransportEvent>.Continuation
    private let told: AsyncStream<CallUpdate>.Continuation
    private let session: SessionKey
    private weak var model: AppModel?
    private weak var call: CallModel?
    /// One second in the app; tests run the same script in milliseconds.
    private let beat: Duration
    private var playing: Task<Void, Never>?
    enum Answer: Equatable { case sent, discarded }

    private(set) var answer: Answer?
    /// The hands-free grant the phone asked for at the start, taken as the Mac would; tests set `grants` themselves.
    private(set) var handsFree = false
    var grants = DemoCall.grantsByDefault
    private(set) var muted = false
    private(set) var speaker = true

    static let proposal = CallProposal(id: "demo-proposal", text: "When you're done, run the full check, then open a pull request that says what changed.",
                                       delivery: .afterTurn)
    static let callID = "demo-call"
    /// The script's lines, which `CallStage` says too, so a staged moment reads as the demo's call at that point.
    static let question = "What's it doing right now?"
    static let instruction = "When it's done, have it run the full check and open a pull request."
    static func taken(by agent: String) -> String { "Got it. I'll tell \(agent) to do that after this turn." }

    init(session: SessionKey, model: AppModel, call: CallModel, beat: Duration = .seconds(1)) {
        self.session = session; self.model = model; self.call = call; self.beat = beat
        (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self)
        (updates, told) = AsyncStream.makeStream(of: CallUpdate.self)
    }

    func start(exchange: @escaping @MainActor (String) async throws -> String) async throws {
        heard.yield(.connecting)
        _ = try await exchange("v=0 demo offer")
        playing = Task { [weak self] in await self?.play() }
    }

    func exchange(_ offer: String) async throws -> String {
        try await Task.sleep(for: beat * 1.5)
        return "v=0 demo answer"
    }

    func exchange(_ offer: String, handsFree reason: String?) async throws -> CallAnswer {
        let sdp = try await exchange(offer)
        handsFree = reason != nil && grants
        return CallAnswer(sdp: sdp, handsFree: handsFree)
    }

    func stopHandsFree() { handsFree = false }

    var takesHandsFree: Bool { grants }

    static var grantsByDefault: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--hands-free")
        #else
        false
        #endif
    }

    func setMuted(_ muted: Bool) { self.muted = muted }

    func setSpeaker(_ on: Bool) { speaker = on }

    func end() async {
        playing?.cancel()
        heard.finish()
        told.finish()
    }

    /// The Mac hears what a sent one became once its reply has settled, which the script waits for.
    func sent(_ proposal: CallProposal, turn: String?) { answer = .sent }

    var takesRetry: Bool { true }

    func discarded(_ proposal: CallProposal) {
        answer = .discarded
        tell(proposal, .discarded)
    }

    func withdrawn(_ proposal: CallProposal) { tell(proposal, .withdrawn) }

    /// As the Mac's broker says it: the whole call, with the proposal where it stands.
    private func tell(_ proposal: CallProposal, _ state: CallProposalState) {
        var proposal = proposal
        proposal.state = state
        proposal.handsFree = handsFree ? true : nil
        told.yield(CallUpdate(callID: Self.callID, sessionID: session, state: .live, proposal: proposal, handsFree: handsFree ? true : nil))
    }

    func hangUp() async {}

    private func play() async {
        heard.yield(.connected)
        guard await pause(0.6),
              await say(.you, Self.question),
              await say(.voice, opener),
              await say(.you, Self.instruction),
              await say(.voice, Self.taken(by: agent)) else { return }
        tell(Self.proposal, .proposed)
        // Hands-free it has gone already; one that needs Face ID waits for Send.
        for _ in 0..<80 where answer == nil {
            guard await pause(0.1) else { return }
        }
        switch answer {
        case nil:
            _ = await say(.voice, "It's on your screen. Tap Send when you're ready.")
            return
        case .discarded?:
            _ = await say(.voice, "Okay, I won't send it.")
            return
        case .sent?: break
        }
        // The demo's reply path answers on its own clock; the Mac's queue lists it once it has.
        for _ in 0..<100 where call?.handoffState == .sending {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
        queue(true)
        tell(Self.proposal, .queued)
        guard await pause(4) else { return }
        guard call?.handoffState == .queued else {
            _ = await say(.voice, "Okay, I took it back. \(agent) won't see it.")
            return
        }
        queue(false)
        if let turn = call?.handoff?.turn { model?.transcripts.mark(turn, in: session, .read) }
        tell(Self.proposal, .read)
        guard await pause(3) else { return }
        if call?.request != nil {
            _ = await say(.voice, "\(agent) has your message. It still needs your answer on that request before it can go on.")
        } else {
            finishTurn()
            _ = await say(.voice, "\(agent) is done. The check passed, and the pull request is open.")
        }
    }

    /// The sent reply in the Mac's queue for the turn's end, as its list would bring it, until the agent takes it.
    private func queue(_ listed: Bool) {
        guard let model else { return }
        var queued = (model.sessions.session(session)?.queued ?? []).filter { $0.id != Self.proposal.id }
        if listed { queued.append(QueuedReply(id: Self.proposal.id, text: Self.proposal.text)) }
        model.sessions.setQueued(queued, for: session)
    }

    private var agent: String { model?.sessions.session(session)?.agent.title ?? AgentProvider.claude.title }

    private var opener: String {
        if let request = call?.request {
            if case .command(let command) = request.action { return "It wants to run \(RequestText.visible(command)). Allow or Deny is on your screen." }
            return "It's asking: \(RequestText.visible(request.cardHeadline)) Allow or Deny is on your screen."
        }
        guard let step = model?.sessions.session(session)?.step, let first = step.first else { return "It's waiting for you." }
        return "It's \(first.lowercased())\(step.dropFirst())."
    }

    /// The word on the agent's turn, as the Mac's list would bring it.
    private func finishTurn() {
        guard let model else { return }
        var sessions = model.sessions.sessions
        guard let index = sessions.firstIndex(where: { $0.id == session }) else { return }
        sessions[index].status = .finished
        sessions[index].step = nil
        sessions[index].statusAt = Date.now.timeIntervalSince1970
        model.sessions.replace(sessions, finished: [:])
    }

    /// Word by word under one id, as the voice model's transcript arrives, with levels for whoever speaks as often as the
    /// transport sends them, the way speech goes: up and down again for each syllable, about five a second, some louder
    /// than others, and almost nothing for a moment at a comma or a stop.
    private func say(_ speaker: CallSpeaker, _ text: String) async -> Bool {
        let words = text.split(separator: " ")
        let id = UUID().uuidString
        var syllable = 0
        func level(_ level: Double) {
            heard.yield(.levels(speaker == .you ? CallLevels(you: Float(level), voice: 0) : CallLevels(you: 0, voice: Float(level))))
        }
        for count in 1...words.count {
            heard.yield(.caption(CallCaption(id: id, speaker: speaker, text: words.prefix(count).joined(separator: " "), final: count == words.count)))
            let word = words[count - 1]
            for _ in 0..<Self.syllables(word) {
                let peak = 0.45 + 0.5 * abs(sin(Double(syllable) * 2.3))
                syllable += 1
                for share in [1, 0.3] {
                    level(peak * share)
                    guard await pause(0.1) else { return false }
                }
            }
            if let last = word.last, ",.?!".contains(last) {
                level(0.03)
                guard await pause(0.15) else { return false }
            }
        }
        heard.yield(.levels(.silent))
        return await pause(0.7)
    }

    /// Near enough: its runs of vowels.
    static func syllables(_ word: Substring) -> Int {
        var count = 0
        var inVowel = false
        for character in word.lowercased() {
            let vowel = "aeiouy".contains(character)
            if vowel, !inVowel { count += 1 }
            inVowel = vowel
        }
        return max(1, count)
    }

    private func pause(_ beats: Double) async -> Bool {
        do { try await Task.sleep(for: beat * beats) } catch { return false }
        return !Task.isCancelled
    }
}

extension DemoData {
    /// `--permissive`: Ship runs without asking, so a call's hands-free grant (`--hands-free`) can be looked at.
    static func permissive(_ rows: [RemoteSession]) -> [RemoteSession] {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("--permissive") else { return rows }
        return rows.map { row in
            guard row.id == ID.ship else { return row }
            var row = row
            row.settings = SessionSettings(model: row.settings?.model, effort: row.settings?.effort, mode: .bypassPermissions)
            return row
        }
        #else
        rows
        #endif
    }
}
