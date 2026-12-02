import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import UIKit
import XCTest
@testable import SideARemote

/// Both ends of a call, recording what the call asked of them.
private final class FakeLine: CallTransport, CallHost {
    nonisolated deinit {}

    let events: AsyncStream<CallTransportEvent>
    let updates: AsyncStream<CallUpdate>
    let heard: AsyncStream<CallTransportEvent>.Continuation
    let told: AsyncStream<CallUpdate>.Continuation
    var answers: [String] = []
    var ends = 0
    var hangUps = 0
    var decisions: [Bool] = []
    var sentTurns: [String?] = []
    var muted = false

    init() {
        (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self)
        (updates, told) = AsyncStream.makeStream(of: CallUpdate.self)
    }

    func start(exchange: @escaping @MainActor (String) async throws -> String) async throws { answers.append(try await exchange("offer")) }
    func exchange(_ offer: String) async throws -> String { "answer to \(offer)" }
    func setMuted(_ muted: Bool) { self.muted = muted }
    func end() async {
        ends += 1
        heard.finish()
        told.finish()
    }
    func sent(_ proposal: CallProposal, turn: String?) {
        decisions.append(true)
        sentTurns.append(turn)
    }
    func discarded(_ proposal: CallProposal) { decisions.append(false) }
    var withdrawals: [String] = []
    func withdrawn(_ proposal: CallProposal) { withdrawals.append(proposal.id) }
    var takesRetry = true
    /// A host that doesn't answer: its hang-up waits until `answerHangUp`.
    var holdsHangUp = false
    private var heldHangUp: CheckedContinuation<Void, Never>?
    func hangUp() async {
        hangUps += 1
        if holdsHangUp { await withCheckedContinuation { heldHangUp = $0 } }
    }
    func answerHangUp() {
        heldHangUp?.resume()
        heldHangUp = nil
    }

    var line: CallLine { CallLine(transport: self, host: self) }
}

@MainActor
final class CallModelTests: XCTestCase {
    private func until(_ what: String, within attempts: Int = 1000, _ condition: () -> Bool) async throws {
        for _ in 0..<attempts {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    private func live(_ fake: FakeLine, clock: @escaping () -> Date = Date.init) async throws -> CallModel {
        let call = CallModel(sessionID: "s", macID: "m", model: nil, now: clock)
        call.dial { .success(fake.line) }
        try await until("answered") { fake.answers == ["answer to offer"] }
        fake.heard.yield(.connected)
        try await until("live") { call.state.isLive }
        return call
    }

    /// Hanging up at a Mac that can't be reached runs out its request's time; the call is over for the phone at once,
    /// mic, dictation and Call button and all, and the lease ends it at the Mac.
    func testEndingDoesNotWaitForTheHostToAnswer() async throws {
        let fake = FakeLine()
        fake.holdsHangUp = true
        let call = try await live(fake)
        call.end()
        try await until("hung up at the host") { fake.hangUps == 1 }
        try await until("over") { call.state.isOver }
        XCTAssertEqual(call.state, .ended(.hungUp))
        XCTAssertEqual(fake.ends, 1)
        fake.answerHangUp()
    }

    // MARK: Transitions

    func testStateMovesOnlyForward() {
        let at = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(CallPhase.idle.after(.dial), .connecting)
        XCTAssertEqual(CallPhase.idle.after(.connected(at)), .idle)
        XCTAssertEqual(CallPhase.connecting.after(.connected(at)), .live(since: at))
        XCTAssertEqual(CallPhase.connecting.after(.dial), .connecting)
        XCTAssertEqual(CallPhase.live(since: at).after(.connected(.now)), .live(since: at))
        XCTAssertEqual(CallPhase.live(since: at).after(.end(.hungUp)), .ending(.hungUp))
        XCTAssertEqual(CallPhase.connecting.after(.ended(.microphone)), .ended(.microphone))
        // Hanging up keeps its reason, whatever the line says on the way down, and a second end changes nothing.
        XCTAssertEqual(CallPhase.ending(.hungUp).after(.ended(.dropped)), .ended(.hungUp))
        XCTAssertEqual(CallPhase.ending(.left).after(.end(.hungUp)), .ending(.left))
        for input in [CallPhase.Input.dial, .connected(at), .end(.hungUp), .ended(.dropped)] {
            XCTAssertEqual(CallPhase.ended(.left).after(input), .ended(.left))
        }
    }

    func testCaptionsGrowInPlaceAndKeepTheLastFew() {
        var lines: [CallCaption] = []
        lines = CallCaption.merge(CallCaption(id: "a", speaker: .you, text: "What's", final: false), into: lines, keeping: 3)
        lines = CallCaption.merge(CallCaption(id: "a", speaker: .you, text: "What's it doing?"), into: lines, keeping: 3)
        XCTAssertEqual(lines.map(\.text), ["What's it doing?"])
        for id in ["b", "c", "d"] { lines = CallCaption.merge(CallCaption(id: id, speaker: .voice, text: id), into: lines, keeping: 3) }
        XCTAssertEqual(lines.map(\.id), ["b", "c", "d"])
    }

    func testLevelsNameWhoSpeaks() {
        XCTAssertNil(CallLevels.silent.speaker)
        XCTAssertEqual(CallLevels(you: 0.5, voice: 0).speaker, .you)
        XCTAssertEqual(CallLevels(you: 0.5, voice: 0.5).speaker, .voice)
    }

    func testProposalsGoTheWayTheSessionTakesThem() {
        let working: [Delivery] = [.nextStep, .afterTurn, .interrupt]
        XCTAssertEqual(CallDelivery.now.delivery(offered: working), .nextStep)
        XCTAssertEqual(CallDelivery.now.delivery(offered: [.steer, .afterTurn]), .steer)
        XCTAssertEqual(CallDelivery.afterTurn.delivery(offered: working), .afterTurn)
        XCTAssertEqual(CallDelivery.restart.delivery(offered: working), .interrupt)
        // An idle session offers nothing: each goes as its next prompt.
        for delivery in [CallDelivery.now, .afterTurn, .restart] {
            XCTAssertNil(delivery.delivery(offered: []))
            XCTAssertNil(delivery.sends(offered: []))
        }
        XCTAssertNil(CallDelivery.restart.delivery(offered: [.nextStep]))
        // What the session can't take goes as the composer would send it, and the card says so.
        XCTAssertEqual(CallDelivery.afterTurn.sends(offered: [.nextStep, .interrupt]), .nextStep)
        XCTAssertEqual(CallDelivery.restart.sends(offered: [.steer]), .steer)
        XCTAssertEqual(CallDelivery(rawValue: "later").sends(offered: [.interrupt]), nil, "never an interrupt it didn't ask for")
        XCTAssertEqual(CallHandoff.when(.nextStep).title, "After this step")
        XCTAssertEqual(CallHandoff.when(.afterTurn).title, "After this turn")
        XCTAssertEqual(CallHandoff.when(nil).title, "Now")
    }

    func testHandoffFollowsItsReply() {
        let proposal = CallProposal(id: "p", text: "Run the check.", delivery: .afterTurn)
        func bubble(_ stage: ReplyProgress.Stage) -> TranscriptStore.Outgoing { .init(id: "t", text: proposal.text, at: .now, state: stage) }
        var handoff = CallHandoff(proposal: proposal)
        XCTAssertEqual(handoff.state(outgoing: [], shown: false, unsent: nil), .proposed)
        handoff.decision = .sent(turn: "t")
        let stages: [(ReplyProgress.Stage, CallHandoff.State)] = [(.sending, .sending), (.queued, .queued), (.held, .queued), (.note, .queued),
                                                                (.sent, .sent), (.read, .read), (.takingBack, .takingBack), (.withdrawn, .takenBack)]
        for (stage, state) in stages { XCTAssertEqual(handoff.state(outgoing: [bubble(stage)], shown: false, unsent: nil), state, "\(stage)") }
        // Gone from the bubbles: shown in the transcript, given back unsent, or neither (delivered).
        XCTAssertEqual(handoff.state(outgoing: [], shown: true, unsent: nil), .read)
        let unsent = TranscriptStore.Unsent(text: proposal.text, reason: "Codex is busy.", item: nil)
        XCTAssertEqual(handoff.state(outgoing: [], shown: false, unsent: unsent), .failed("Codex is busy."))
        let other = TranscriptStore.Unsent(text: "Something else.", reason: "No.", item: nil)
        XCTAssertEqual(handoff.state(outgoing: [], shown: false, unsent: other), .sent)
        // With nothing of its own to follow, the host's word past sent.
        handoff.proposal.state = .read
        XCTAssertEqual(handoff.state(outgoing: [], shown: false, unsent: nil), .read)
        XCTAssertEqual(handoff.state(outgoing: [bubble(.queued)], shown: false, unsent: nil), .read, "whichever heard further along")
        XCTAssertEqual(handoff.state(outgoing: [bubble(.unsent)], shown: false, unsent: unsent), .failed("Codex is busy."), "a failure is this phone's to say")
        // Taken back: gone unread is taken back; read after all, or kept back, it is where it stands.
        handoff.takenBack = true
        XCTAssertEqual(handoff.state(outgoing: [], shown: false, unsent: nil), .read, "the host heard it read")
        handoff.proposal.state = .queued
        XCTAssertEqual(handoff.state(outgoing: [], shown: false, unsent: nil), .takenBack)
        XCTAssertEqual(handoff.state(outgoing: [], shown: true, unsent: nil), .read)
        XCTAssertEqual(handoff.state(outgoing: [bubble(.note)], shown: false, unsent: nil), .queued)
        handoff.decision = .discarded
        XCTAssertEqual(handoff.state(outgoing: [bubble(.read)], shown: true, unsent: nil), .discarded)

        // One this phone never answered, as the host settled it.
        var lapsed = CallHandoff(proposal: proposal)
        lapsed.proposal.state = .failed
        lapsed.proposal.reason = "Not sent in time."
        XCTAssertEqual(lapsed.state(outgoing: [], shown: false, unsent: nil), .failed("Not sent in time."))
    }

    func testCaptionsComeFromTheChannelsDeltas() {
        var lines = CallCaptionLines()
        XCTAssertNil(lines.add(.you, id: nil, delta: ""))
        XCTAssertEqual(lines.add(.you, id: nil, delta: "What's")?.text, "What's")
        let you = lines.add(.you, id: nil, delta: " it doing?")
        XCTAssertEqual(you?.text, "What's it doing?")
        let voice = lines.add(.voice, id: "r1", delta: "It's")
        XCTAssertNotEqual(voice?.id, you?.id)
        XCTAssertEqual(lines.add(.voice, id: "r1", delta: " testing.")?.text, "It's testing.")
        XCTAssertEqual(lines.add(.you, id: nil, delta: "Thanks")?.id == you?.id, false, "the other side spoke between")
        XCTAssertEqual(lines.add(.voice, id: "r1", delta: " Done.")?.text, "It's testing. Done.", "an item keeps its line")
    }

    func testOnlyTheBundledPageGetsTheMicrophone() throws {
        let page = try XCTUnwrap(WebCallTransport.page)
        XCTAssertTrue(WebCallTransport.grants(.microphone, origin: "file", mainFrame: true, frame: page, page: page))
        XCTAssertFalse(WebCallTransport.grants(.camera, origin: "file", mainFrame: true, frame: page, page: page))
        XCTAssertFalse(WebCallTransport.grants(.cameraAndMicrophone, origin: "file", mainFrame: true, frame: page, page: page))
        XCTAssertFalse(WebCallTransport.grants(.microphone, origin: "file", mainFrame: false, frame: page, page: page))
        XCTAssertFalse(WebCallTransport.grants(.microphone, origin: "https", mainFrame: true, frame: URL(string: "https://example.com"), page: page))
        XCTAssertFalse(WebCallTransport.grants(.microphone, origin: "file", mainFrame: true, frame: page.deletingLastPathComponent(), page: page))
        let html = try String(contentsOf: page, encoding: .utf8)
        XCTAssertFalse(html.contains("session.close"), "the phone never closes the session itself")
        XCTAssertFalse(html.contains("http"), "the page loads nothing")
    }

    func testAHostEndSaysWhy() {
        XCTAssertNil(CallEndReason.hungUp.words(.macos))
        XCTAssertEqual(CallEndReason.sleep.words(.macos), "Your Mac went to sleep.")
        XCTAssertEqual(CallEndReason.callsOff.words(.linux), "Calls were turned off on your computer.")
        let lost = CallScreen.describe(.closed(.leaseLapsed))
        XCTAssertTrue(lost.again)
        XCTAssertEqual(lost.detail, "Lost the connection to your Mac.")
        XCTAssertFalse(CallScreen.describe(.closed(.tooLong)).again)
    }

    func testClockReadsLikeThePhoneApp() {
        XCTAssertEqual(Formatting.clock(0), "0:00")
        XCTAssertEqual(Formatting.clock(42.9), "0:42")
        XCTAssertEqual(Formatting.clock(725), "12:05")
        XCTAssertEqual(Formatting.clock(3723), "1:02:03")
    }

    // MARK: A call

    func testCallConnectsCountsAndEndsOnce() async throws {
        var clock = Date(timeIntervalSince1970: 1_000)
        let fake = FakeLine()
        let call = try await live(fake) { clock }
        var ended = 0
        call.onEnd = { _ in ended += 1 }
        clock += 65
        XCTAssertEqual(call.elapsed(at: clock), 65)
        call.end()
        call.end()
        XCTAssertEqual(call.state, .ending(.hungUp))
        try await until("ended") { call.state.isOver }
        fake.heard.yield(.ended(.dropped))
        call.end(.left)
        XCTAssertEqual(call.state, .ended(.hungUp))
        XCTAssertEqual(fake.ends, 1)
        XCTAssertEqual(fake.hangUps, 1)
        XCTAssertEqual(ended, 1)
        clock += 100
        XCTAssertEqual(call.elapsed(at: clock), 65, "an ended call keeps the length it had")
    }

    func testMuteSilencesYouAndADroppedLineTellsTheHost() async throws {
        let fake = FakeLine()
        let call = try await live(fake)
        call.toggleMute()
        XCTAssertTrue(fake.muted)
        fake.heard.yield(.levels(CallLevels(you: 0.7, voice: 0.2)))
        try await until("levels") { call.levels.voice == 0.2 }
        XCTAssertEqual(call.levels.you, 0)
        fake.heard.yield(.caption(CallCaption(id: "1", speaker: .voice, text: "Hi.")))
        try await until("caption") { call.captions.count == 1 }
        fake.heard.yield(.ended(.dropped))
        try await until("dropped") { call.state == .ended(.dropped) }
        try await until("host told") { fake.hangUps == 1 }
        XCTAssertEqual(call.levels, .silent)
    }

    private func update(_ proposal: CallProposal? = nil, state: SideAProtocol.CallState = .live, ended: CallEndReason? = nil) -> CallUpdate {
        CallUpdate(callID: "c", sessionID: "s", state: state, proposal: proposal, ended: ended)
    }

    func testHostCanEndTheCallAndNewProposalsReplaceOld() async throws {
        let fake = FakeLine()
        let call = try await live(fake)
        fake.told.yield(update(CallProposal(id: "1", text: "One.", delivery: .now)))
        fake.told.yield(update(CallProposal(id: "2", text: "Two.", delivery: .now)))
        try await until("second") { call.handoff?.proposal.id == "2" }
        call.discard()
        XCTAssertEqual(call.handoffState, .discarded)
        XCTAssertEqual(fake.decisions, [false])
        fake.told.yield(update(state: .ended, ended: .tooLong))
        try await until("ended") { call.state == .ended(.closed(.tooLong)) }
        XCTAssertEqual(fake.ends, 1)
    }

    func testTheVoiceCanTakeBackWhatItProposed() async throws {
        let fake = FakeLine()
        let call = try await live(fake)
        var proposal = CallProposal(id: "1", text: "Run the linter.", delivery: .afterTurn)
        fake.told.yield(update(proposal))
        try await until("shown") { call.handoffState == .proposed }
        proposal.state = .withdrawn
        fake.told.yield(update(proposal))
        try await until("taken off the screen") { call.handoff == nil }
        // The same words for a newer turn come under a new id, still waiting for Send.
        fake.told.yield(update(CallProposal(id: "2", text: "Run the linter.", delivery: .afterTurn)))
        try await until("shown again") { call.handoff?.proposal.id == "2" }
        var lapsed = CallProposal(id: "2", text: "Run the linter.", delivery: .afterTurn, state: .failed)
        lapsed.reason = "Not sent in time."
        fake.told.yield(update(lapsed))
        try await until("lapsed") { call.handoffState == .failed("Not sent in time.") }
        XCTAssertFalse(call.canRetry, "nothing of this phone's to send again")
        call.send()
        XCTAssertTrue(fake.decisions.isEmpty, "only a proposal waiting on screen is sent")
        fake.told.yield(update(state: .ended, ended: .hungUp))
        try await until("ended") { call.state == .ended(.hungUp) }
    }

    func testAFailedConnectEndsWithItsReason() async throws {
        let call = CallModel(sessionID: "s", macID: "m", model: nil)
        call.dial { .failure(.microphone) }
        try await until("ended") { call.state.isOver }
        XCTAssertEqual(call.state, .ended(.microphone))
        XCTAssertNil(call.elapsed(at: .now))
    }

    func testEndingWhileDialingHangsUpTheLineThatComesUp() async throws {
        let fake = FakeLine()
        let call = CallModel(sessionID: "s", macID: "m", model: nil)
        let gate = AsyncStream.makeStream(of: Void.self)
        call.dial {
            for await _ in gate.stream { break }
            return .success(fake.line)
        }
        call.end()
        try await until("ended") { call.state.isOver }
        gate.continuation.yield()
        try await until("late line hung up") { fake.ends == 1 && fake.hangUps == 1 }
        XCTAssertTrue(fake.answers.isEmpty)
    }

    // MARK: Hands-free

    /// A live call on one of the demo's sessions, whose reply path answers on its own clock.
    private func handsFree(on session: SessionKey = DemoData.ID.ship) async throws -> (CallModel, FakeLine, AppModel) {
        let model = AppModel.demo()
        let fake = FakeLine()
        let call = CallModel(sessionID: session, macID: model.macID, model: model)
        call.dial { .success(fake.line) }
        try await until("answered") { fake.answers == ["answer to offer"] }
        fake.heard.yield(.connected)
        try await until("live") { call.state.isLive }
        return (call, fake, model)
    }

    private func bubbles(_ text: String, in model: AppModel, _ session: SessionKey = DemoData.ID.ship) -> [TranscriptStore.Outgoing] {
        (model.transcripts.outgoing[session] ?? []).filter { $0.text == text }
    }

    func testAProposalGoesOnceTheWaySendSendsIt() async throws {
        let (call, fake, model) = try await handsFree()
        let proposal = CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn, seen: "t1")
        fake.told.yield(update(proposal))
        try await until("sent") { fake.decisions == [true] }
        let turn = try XCTUnwrap(fake.sentTurns.compactMap { $0 }.first, "the host follows the reply's own bubble")
        XCTAssertEqual(bubbles(proposal.text, in: model).map(\.id), [turn], "the words, as this phone's own reply")
        XCTAssertEqual(call.handoff?.decision, .sent(turn: turn))
        XCTAssertEqual(call.handoffState, .sending)
        try await until("queued") { call.handoffState == .queued }
        call.send()
        XCTAssertEqual(fake.decisions, [true], "a tap on one already sent sends nothing")
        call.end()
        try await until("ended") { call.state.isOver }
    }

    func testTheSameProposalDeliveredAgainIsNeverSentTwice() async throws {
        let (call, fake, model) = try await handsFree()
        let first = CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn, seen: "t1")
        fake.told.yield(update(first))
        fake.told.yield(update(first))
        try await until("sent") { fake.decisions == [true] }
        try await until("answered") { call.handoffState == .queued }
        // A reconnect reads the call back with the same proposal, and the host's own word on it follows.
        fake.told.yield(update(first))
        var queued = first
        queued.state = .queued
        fake.told.yield(update(queued))
        try await until("the host's word") { call.handoff?.proposal.state == .queued }
        let next = CallProposal(id: "p2", text: "Then open a pull request.", delivery: .afterTurn, seen: "t1")
        fake.told.yield(update(next))
        try await until("the next one went") { fake.decisions == [true, true] }
        // The first again, from a read-back older than the socket: shown as sent, not sent again.
        fake.told.yield(update(first))
        try await until("shown again") { call.handoff?.proposal.id == "p1" }
        XCTAssertEqual(call.handoff?.decision, .sent(turn: fake.sentTurns.compactMap { $0 }.first))
        XCTAssertEqual(fake.decisions, [true, true])
        XCTAssertEqual(bubbles(first.text, in: model).count, 1)
        XCTAssertEqual(bubbles(next.text, in: model).count, 1)
        call.end()
        try await until("ended") { call.state.isOver }
    }

    func testAReplyThatNeedsFaceIDWaitsOnTheCardForSend() async throws {
        // A shell command: Face ID for any session.
        let (call, fake, model) = try await handsFree()
        let shell = CallProposal(id: "p1", text: "!git push", delivery: .now)
        fake.told.yield(update(shell))
        try await until("on the card") { call.handoffState == .proposed }
        XCTAssertEqual(call.handoff?.asks, true)
        XCTAssertTrue(fake.decisions.isEmpty)
        XCTAssertTrue(bubbles(shell.text, in: model).isEmpty)
        call.send()
        XCTAssertEqual(fake.decisions, [true], "Send, tapped, sends it")
        call.end()
        try await until("ended") { call.state.isOver }

        // A session whose permission mode isn't known: Face ID for every reply.
        let (unknown, other, otherModel) = try await handsFree(on: DemoData.ID.postgres)
        let plain = CallProposal(id: "p2", text: "Run the migration again.", delivery: .afterTurn)
        other.told.yield(update(plain))
        try await until("on the card") { unknown.handoffState == .proposed }
        XCTAssertTrue(other.decisions.isEmpty)
        unknown.discard()
        XCTAssertEqual(other.decisions, [false])
        XCTAssertTrue(bubbles(plain.text, in: otherModel, DemoData.ID.postgres).isEmpty)
        unknown.end()
        try await until("ended") { unknown.state.isOver }
    }

    func testOnlyAProposedOneIsEverSent() async throws {
        let (call, fake, model) = try await handsFree()
        let text = "Run the full check."
        for (index, state) in [CallProposalState.stale, .failed, .withdrawn, .discarded].enumerated() {
            fake.told.yield(update(CallProposal(id: "p\(index)", text: text, delivery: .afterTurn, seen: "t1", state: state)))
        }
        fake.told.yield(update(CallProposal(id: "marker", text: "Then open a pull request.", delivery: .afterTurn)))
        try await until("the one after them went") { fake.decisions == [true] }
        XCTAssertTrue(bubbles(text, in: model).isEmpty)
        call.end()
        try await until("ended") { call.state.isOver }

        // One waiting on the card for Send whose turn moves on can't be sent any more, and says so.
        let (gated, other, _) = try await handsFree()
        var waiting = CallProposal(id: "p9", text: "!make release", delivery: .now, seen: "t1")
        other.told.yield(update(waiting))
        try await until("on the card") { gated.handoffState == .proposed }
        waiting.state = .stale
        other.told.yield(update(waiting))
        try await until("stale") { gated.handoffState == .failed("The session moved on.") }
        gated.send()
        XCTAssertTrue(other.decisions.isEmpty)
        XCTAssertFalse(gated.canRetry)
        gated.end()
        try await until("ended") { gated.state.isOver }
    }

    func testWordsTheMacWantsFaceIDForWaitOnTheCardForSend() async throws {
        let (call, fake, model) = try await handsFree()
        let session = DemoData.ID.ship
        let proposal = CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn, seen: "t1")
        fake.told.yield(update(proposal))
        try await until("sent") { fake.decisions == [true] }
        let turn = try XCTUnwrap(fake.sentTurns.compactMap { $0 }.first)
        // The reply route wanted Face ID after all; nothing asked for it, so the words come back unsent.
        model.transcripts.fail(turn, in: session, reason: "Needs Face ID.", item: nil, refusal: ReplyRefusal(code: .confirmRequired))
        try await until("back on the card") { call.handoffState == .proposed }
        XCTAssertEqual(call.handoff?.asks, true)
        XCTAssertEqual(call.handoff?.decision, .open)
        XCTAssertFalse(call.canRetry, "Send, not Retry")
        call.send()
        XCTAssertEqual(fake.decisions, [true, true])
        XCTAssertNil(model.transcripts.unsent[session], "the words went as this reply, not again from the composer")
        XCTAssertEqual(bubbles(proposal.text, in: model).count, 1)
        try await until("answered") { call.handoffState == .queued }

        // The same, as the host says it: `failed` for `confirm_required` waits for Send.
        var waiting = CallProposal(id: "p2", text: "Then open a pull request.", delivery: .afterTurn, seen: "t1", state: .failed)
        waiting.reason = "confirm_required"
        fake.told.yield(update(waiting))
        try await until("on the card") { call.handoff?.proposal.id == "p2" && call.handoffState == .proposed }
        XCTAssertEqual(call.handoff?.asks, true)
        XCTAssertEqual(fake.decisions, [true, true])
        call.discard()
        XCTAssertEqual(fake.decisions, [true, true, false])
        call.end()
        try await until("ended") { call.state.isOver }
    }

    func testNothingGoesBeforeTheCallIsLiveOrOnceItIsEnding() async throws {
        let model = AppModel.demo()
        let fake = FakeLine()
        let call = CallModel(sessionID: DemoData.ID.ship, macID: model.macID, model: model)
        call.dial { .success(fake.line) }
        try await until("answered") { fake.answers == ["answer to offer"] }
        let early = CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn)
        call.apply(update(early))
        XCTAssertTrue(fake.decisions.isEmpty, "still connecting")
        XCTAssertEqual(call.handoffState, .proposed)
        fake.heard.yield(.connected)
        try await until("sent once live") { fake.decisions == [true] }

        // The host is ending its side: what it shows now stays unsent.
        call.apply(update(CallProposal(id: "p2", text: "Then open a pull request.", delivery: .afterTurn), state: .ending))
        XCTAssertEqual(call.handoff?.proposal.id, "p2")
        XCTAssertEqual(fake.decisions, [true])
        call.end()
        try await until("ended") { call.state.isOver }
        call.apply(update(CallProposal(id: "p3", text: "And tag it.", delivery: .afterTurn)))
        XCTAssertEqual(call.handoff?.proposal.id, "p2", "an ended call shows nothing new")
        XCTAssertEqual(fake.decisions, [true])
        XCTAssertTrue(bubbles("Then open a pull request.", in: model).isEmpty)
        XCTAssertTrue(bubbles("And tag it.", in: model).isEmpty)
    }

    func testANewProposalWaitsForTheLastReplyToBeAnswered() async throws {
        let (call, fake, model) = try await handsFree()
        let first = CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn)
        fake.told.yield(update(first))
        try await until("sent") { fake.decisions == [true] }
        let next = CallProposal(id: "p2", text: "Then open a pull request.", delivery: .afterTurn)
        fake.told.yield(update(next))
        try await until("shown") { call.handoff?.proposal.id == "p2" }
        XCTAssertEqual(bubbles(first.text, in: model).first?.state, .sending)
        XCTAssertEqual(fake.decisions, [true], "the first is still in flight")
        XCTAssertEqual(call.handoffState, .sending)
        try await until("sent once the first was answered") { fake.decisions == [true, true] }
        XCTAssertNotEqual(bubbles(first.text, in: model).first?.state, .sending)
        call.end()
        try await until("ended") { call.state.isOver }
    }

    func testAFailedReplyOffersRetryWhenTheHostTakesIt() async throws {
        let (call, fake, model) = try await handsFree()
        let proposal = CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn)
        fake.told.yield(update(proposal))
        try await until("sent") { fake.decisions == [true] }
        let turn = try XCTUnwrap(fake.sentTurns.compactMap { $0 }.first)
        // The reply route refuses it, as a session that moved on would.
        model.transcripts.fail(turn, in: DemoData.ID.ship, reason: "The session moved on.", item: nil)
        XCTAssertEqual(call.handoffState, .failed("The session moved on."))
        fake.takesRetry = false
        XCTAssertFalse(call.canRetry, "a host that keeps a failure failed gets no second reply")
        fake.takesRetry = true
        XCTAssertTrue(call.canRetry)
        call.retry()
        XCTAssertEqual(fake.decisions, [true, true], "the host follows the reply it goes again as")
        let again = try XCTUnwrap(fake.sentTurns.compactMap { $0 }.last)
        XCTAssertNotEqual(again, turn)
        XCTAssertEqual(call.handoff?.decision, .sent(turn: again))
        try await until("answered") { call.handoffState == .queued }
        XCTAssertEqual(bubbles(proposal.text, in: model).count, 1)
        call.end()
        try await until("ended") { call.state.isOver }
    }

    func testTakeBackWhileTheAgentHasntReadIt() async throws {
        let (call, fake, model) = try await handsFree()
        let session = DemoData.ID.ship
        let proposal = CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn)
        fake.told.yield(update(proposal))
        try await until("queued") { call.handoffState == .queued }
        XCTAssertFalse(call.canTakeBack, "not until the Mac's queue lists it")
        let listed = model.sessions.session(session)?.queued ?? []
        model.sessions.setQueued(listed + [QueuedReply(id: "q-call", text: proposal.text)], for: session)
        XCTAssertTrue(call.canTakeBack)
        call.takeBack()
        try await until("taken back") { call.handoffState == .takenBack }
        XCTAssertEqual(fake.withdrawals, ["p1"], "the host hears it, so the voice doesn't say it went")
        XCTAssertFalse(call.canTakeBack)
        XCTAssertEqual(model.sessions.session(session)?.queued, listed, "out of the Mac's queue")
        XCTAssertTrue(bubbles(proposal.text, in: model).isEmpty)

        // Read, there is nothing to take back.
        let next = CallProposal(id: "p2", text: "Then open a pull request.", delivery: .afterTurn)
        fake.told.yield(update(next))
        try await until("queued") { call.handoff?.proposal.id == "p2" && call.handoffState == .queued }
        model.sessions.setQueued(listed + [QueuedReply(id: "q-next", text: next.text)], for: session)
        let turn = try XCTUnwrap(call.handoff?.turn)
        model.transcripts.mark(turn, in: session, .read)
        XCTAssertEqual(call.handoffState, .read)
        XCTAssertFalse(call.canTakeBack)
        call.end()
        try await until("ended") { call.state.isOver }
    }

    // MARK: The demo's call

    func testDemoCallPlaysThroughSendingTheProposalHandsFree() async throws {
        let model = AppModel.demo()
        let session = DemoData.ID.ship
        let call = CallModel(sessionID: session, macID: model.macID, model: model)
        let demo = DemoCall(session: session, model: model, call: call, beat: .milliseconds(20))
        call.dial { .success(CallLine(transport: demo, host: demo)) }
        var seen: [CallHandoff.State] = []
        var listed = false
        for _ in 0..<1200 {
            if let state = call.handoffState, seen.last != state { seen.append(state) }
            if call.canTakeBack { listed = true }
            if call.captions.last?.text.contains("is done") == true, call.captions.last?.final == true { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(call.state.isLive)
        XCTAssertEqual(seen, [.sending, .queued, .read], "never waiting on a tap")
        XCTAssertEqual(call.handoff?.proposal.id, DemoCall.proposal.id)
        XCTAssertEqual(call.handoff?.proposal.state, .read, "as the host said it last")
        XCTAssertEqual(demo.answer, .sent)
        XCTAssertTrue(listed, "Take Back while it waited in the queue")
        XCTAssertFalse(call.canTakeBack, "not once it was read")
        XCTAssertEqual(model.transcripts.outgoing[session]?.last?.text, DemoCall.proposal.text, "sent as this phone's own reply")
        XCTAssertEqual(model.sessions.session(session)?.status, .finished)
        XCTAssertEqual(call.captions.map(\.speaker), [.you, .voice, .voice])
        call.end()
        try await until("ended") { call.state.isOver }
    }

    func testDemoCallWaitsForSendWhereFaceIDIsNeeded() async throws {
        let model = AppModel.demo()
        // No permission mode known: a reply to it takes Face ID, and the call screen says so from the start.
        let session = DemoData.ID.postgres
        XCTAssertNil(model.sessions.session(session)?.settings?.mode)
        let call = CallModel(sessionID: session, macID: model.macID, model: model)
        XCTAssertTrue(call.confirmsEach)
        XCTAssertFalse(CallModel(sessionID: DemoData.ID.ship, macID: model.macID, model: model).confirmsEach, "a session in a mode that asks goes hands-free")
        let demo = DemoCall(session: session, model: model, call: call, beat: .milliseconds(2))
        call.dial { .success(CallLine(transport: demo, host: demo)) }
        try await until("on the card") { call.handoffState == .proposed }
        XCTAssertEqual(call.handoff?.asks, true)
        try await until("the voice says where it is") { call.captions.last?.text.contains("Tap Send") == true && call.captions.last?.final == true }
        XCTAssertNil(demo.answer)
        XCTAssertFalse(model.transcripts.outgoing[session]?.contains { $0.text == DemoCall.proposal.text } ?? false, "nothing went")
        call.end()
        try await until("ended") { call.state.isOver }
    }

    func testAStagedMomentSaysAndProposesWhatTheDemosCallDoes() async throws {
        let model = AppModel.demo()
        let call = CallModel(sessionID: DemoData.ID.postgres, macID: model.macID, model: model)
        call.dial(CallStage.connect(.faceid)(call, model))
        try await until("on the card") { call.handoffState == .proposed }
        XCTAssertEqual(call.handoff?.proposal.text, "When you're done, run the full check, then open a pull request that says what changed.")
        XCTAssertEqual(call.handoff?.proposal.text, DemoCall.proposal.text)
        XCTAssertEqual(call.captions.first?.text, "When it's done, have it run the full check and open a pull request.")
        call.end()
        try await until("ended") { call.state.isOver }
    }

    func testDemoCallReadsTheOpenRequestAndOffersItsAnswers() async throws {
        let model = AppModel.demo()
        let session = DemoData.ID.syncTest
        let call = CallModel(sessionID: session, macID: model.macID, model: model)
        XCTAssertEqual(call.request?.id, DemoData.ID.syncRequest)
        let demo = DemoCall(session: session, model: model, call: call, beat: .milliseconds(2))
        call.dial { .success(CallLine(transport: demo, host: demo)) }
        try await until("read out") { call.captions.contains { $0.speaker == .voice && $0.text.contains("swift test") && $0.final } }
        model.requests.answer(DemoData.ID.syncRequest, .allow(confirmDestructive: false))
        XCTAssertNil(call.request, "answered, it leaves the call screen")
        call.end()
        try await until("ended") { call.state.isOver }
    }

    // MARK: One call, one microphone

    func testOneCallAtATimeAndNoneOverDictation() async throws {
        let calls = Calls()
        var fakes: [FakeLine] = []
        calls.connect = { _, _ in
            let fake = FakeLine()
            fakes.append(fake)
            return { .success(fake.line) }
        }
        let model = AppModel.demo()
        let first = try XCTUnwrap(calls.start(DemoData.ID.ship, on: model))
        XCTAssertTrue(calls.showing)
        XCTAssertTrue(calls.start(DemoData.ID.ship, on: model) === first, "the same session's call opens again")
        let dictation = Dictation()
        XCTAssertFalse(Microphone.shared.take(.dictation, for: dictation), "no dictation during a call")
        let second = try XCTUnwrap(calls.start(DemoData.ID.lan, on: model))
        try await until("first ended") { first.state == .ended(.hungUp) }
        XCTAssertTrue(calls.current === second)
        XCTAssertEqual(Microphone.shared.current, .call)
        second.end()
        try await until("second ended") { calls.current == nil }
        XCTAssertFalse(calls.showing)
        XCTAssertNil(Microphone.shared.current)
        XCTAssertTrue(Microphone.shared.take(.dictation, for: dictation))
        XCTAssertNil(calls.start(DemoData.ID.ship, on: model), "no call over a recording")
        Microphone.shared.release(dictation)
        XCTAssertEqual(fakes.count, 2)
    }

    func testLeavingTheForegroundEndsTheCall() async throws {
        let calls = Calls(watchesForeground: true)
        let fake = FakeLine()
        calls.connect = { _, _ in { .success(fake.line) } }
        let call = try XCTUnwrap(calls.start(DemoData.ID.ship, on: AppModel.demo()))
        try await until("answered") { !fake.answers.isEmpty }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await until("ended") { call.state.isOver }
        XCTAssertEqual(call.state, .ended(.left))
        XCTAssertNil(calls.current)
        XCTAssertFalse(calls.showing)
    }

    /// Nothing can show a call whose Mac has left the app: it ends, and its screen closes rather than stay up blank.
    func testUnpairingTheCallsMacEndsItAndClosesItsScreen() async throws {
        let root = AppRoot(arguments: ["--demo", "--demo-macs", "2"])
        let calls = Calls()
        root.calls = calls
        let fake = FakeLine()
        calls.connect = { _, _ in { .success(fake.line) } }
        let second = root.macs[1]
        let call = try XCTUnwrap(calls.start("s", on: second))
        try await until("answered") { !fake.answers.isEmpty }
        root.forget(root.macs[0].macID)
        XCTAssertTrue(calls.showing, "another Mac's going leaves the call alone")
        root.forget(second.macID)
        XCTAssertFalse(calls.showing)
        try await until("ended") { call.state.isOver }
        XCTAssertNil(calls.current)

        let demo = AppRoot(arguments: ["--demo"])
        demo.calls = calls
        let again = FakeLine()
        calls.connect = { _, _ in { .success(again.line) } }
        let other = try XCTUnwrap(calls.start("s", on: demo.macs[0]))
        try await until("answered again") { !again.answers.isEmpty }
        demo.openDemo()
        XCTAssertFalse(calls.showing)
        try await until("ended by the demo") { other.state.isOver }
    }

    func testAnEndWithSomethingToSayWaitsForClose() async throws {
        let calls = Calls()
        calls.connect = { _, _ in { .failure(.microphone) } }
        let call = try XCTUnwrap(calls.start(DemoData.ID.ship, on: AppModel.demo()))
        try await until("ended") { call.state.isOver }
        XCTAssertTrue(calls.current === call, "the screen says why")
        calls.close()
        XCTAssertNil(calls.current)
    }
}

// Beside the class, whose body is at the length the lint allows.
extension CallModelTests {
    /// A second instruction for the next step, while the first still waits as a note, joins that note: the call follows
    /// the note it went as, so the card doesn't say Sent before it has gone and the next one waits for its answer.
    func testAProposalJoinedToAWaitingNoteFollowsThatNote() async throws {
        let (call, fake, model) = try await handsFree()
        let session = DemoData.ID.ship
        let first = CallProposal(id: "p1", text: "Run the full check.", delivery: .now)
        fake.told.yield(update(first))
        try await until("sent") { fake.decisions == [true] }
        let note = try XCTUnwrap(fake.sentTurns.compactMap { $0 }.first)
        try await until("waiting as a note") { model.transcripts.pendingNote(session)?.id == note }
        let next = CallProposal(id: "p2", text: "Then open a pull request.", delivery: .now)
        fake.told.yield(update(next))
        try await until("sent too") { fake.decisions == [true, true] }
        XCTAssertEqual(fake.sentTurns, [note, note], "the host follows the note both went as")
        XCTAssertEqual(call.handoff?.decision, .sent(turn: note))
        XCTAssertEqual(call.handoffState, .sending)
        XCTAssertEqual(model.transcripts.outgoing[session]?.first { $0.id == note }?.text, "Run the full check.\n\nThen open a pull request.")
        try await until("waiting as a note again") { call.handoffState == .queued }
        call.end()
        try await until("ended") { call.state.isOver }
    }
}
