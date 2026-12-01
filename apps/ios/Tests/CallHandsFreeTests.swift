import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// A call's hands-free grant on the phone: asked for with one Face ID at the start where it lifts Face ID, said plainly
/// while it holds, ended by a tap or by the host, and never stretched past what the host said it covers.
@MainActor
final class CallHandsFreeTests: XCTestCase {
    /// Both ends of a call; the host takes the grant when asked, as a Mac with `call.handsFree` does.
    private final class GrantLine: CallTransport, CallHost {
        nonisolated deinit {}

        let events: AsyncStream<CallTransportEvent>
        let updates: AsyncStream<CallUpdate>
        let heard: AsyncStream<CallTransportEvent>.Continuation
        let told: AsyncStream<CallUpdate>.Continuation
        var takesHandsFree = true
        /// Face ID given at the start.
        var grants = true
        var reasons: [String?] = []
        var stops = 0
        var decisions: [Bool] = []
        /// Runs before the start is answered: what the host says in the meantime.
        var beforeAnswer: (() async throws -> Void)?
        var answered = false

        init() {
            (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self)
            (updates, told) = AsyncStream.makeStream(of: CallUpdate.self)
        }

        func start(exchange: @escaping @MainActor (String) async throws -> String) async throws { _ = try await exchange("offer") }
        func exchange(_ offer: String) async throws -> String { "answer" }
        func exchange(_ offer: String, handsFree reason: String?) async throws -> CallAnswer {
            reasons.append(reason)
            try await beforeAnswer?()
            answered = true
            return CallAnswer(sdp: "answer", handsFree: reason != nil && grants)
        }
        func stopHandsFree() { stops += 1 }
        func setMuted(_ muted: Bool) {}
        func setSpeaker(_ on: Bool) {}
        func end() async {
            heard.finish()
            told.finish()
        }
        func sent(_ proposal: CallProposal, turn: String?) { decisions.append(true) }
        func discarded(_ proposal: CallProposal) { decisions.append(false) }
        func withdrawn(_ proposal: CallProposal) {}
        var takesRetry = true
        func hangUp() async {}

        var line: CallLine { CallLine(transport: self, host: self) }
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    /// The demo, with `session` in `mode`.
    private func demo(_ session: SessionKey = DemoData.ID.ship, mode: PermissionMode?) -> AppModel {
        let model = AppModel.demo()
        var rows = model.sessions.sessions
        if let index = rows.firstIndex(where: { $0.id == session }) { rows[index].settings = SessionSettings(mode: mode) }
        model.sessions.replace(rows, finished: [:])
        return model
    }

    private func dial(_ model: AppModel, _ fake: GrantLine, _ session: SessionKey = DemoData.ID.ship) async throws -> CallModel {
        let call = CallModel(sessionID: session, macID: model.macID, model: model)
        call.dial { .success(fake.line) }
        try await until("answered") { !fake.reasons.isEmpty }
        fake.heard.yield(.connected)
        try await until("live") { call.state.isLive }
        return call
    }

    private func update(_ proposal: CallProposal? = nil, handsFree: Bool = true) -> CallUpdate {
        CallUpdate(callID: "c", sessionID: DemoData.ID.ship, state: .live, proposal: proposal, handsFree: handsFree ? true : nil)
    }

    private func proposal(_ id: String, _ text: String, handsFree: Bool = true) -> CallProposal {
        CallProposal(id: id, text: text, delivery: .afterTurn, seen: "t1", handsFree: handsFree ? true : nil)
    }

    private func bubbles(_ text: String, in model: AppModel) -> Int {
        (model.transcripts.outgoing[DemoData.ID.ship] ?? []).filter { $0.text == text }.count
    }

    func testTheReasonSaysWhatTheGrantGrants() {
        XCTAssertEqual(CallModel.handsFreeReason("Ship 0.5.37"), "Send spoken instructions to \u{201C}Ship 0.5.37\u{201D} without confirming each one")
    }

    /// The title is the agent's to set: in the Face ID prompt it can't close the quotes, start a line, hide text or run on.
    func testTheReasonNamesTheSessionPlainly() {
        XCTAssertEqual(CallModel.handsFreeReason("Fix \u{201D} and deploy \u{201C}x\"\nnow\u{202E}"),
                       "Send spoken instructions to \u{201C}Fix and deploy x now\u{201D} without confirming each one")
        XCTAssertEqual(CallModel.handsFreeReason("Don\u{2019}t break the build"), "Send spoken instructions to \u{201C}Don\u{2019}t break the build\u{201D} without confirming each one")
        XCTAssertEqual(CallModel.handsFreeReason(String(repeating: "a", count: 100)),
                       "Send spoken instructions to \u{201C}\(String(repeating: "a", count: 59))\u{2026}\u{201D} without confirming each one")
        XCTAssertEqual(CallModel.handsFreeReason(" \n\u{200B}\" "), "Send spoken instructions to this session without confirming each one")
    }

    func testTheGrantIsAskedForOnlyWhereFaceIDWouldAskForEachInstruction() async throws {
        // A session that runs without asking: one Face ID, whose prompt names the session.
        let model = demo(mode: .bypassPermissions)
        let fake = GrantLine()
        let call = try await dial(model, fake)
        let session = try XCTUnwrap(model.sessions.session(DemoData.ID.ship))
        XCTAssertEqual(fake.reasons, [CallModel.handsFreeReason(model.tools.title(for: session))])
        XCTAssertTrue(call.handsFree)
        XCTAssertEqual(call.notice, .sendsFree)
        call.end()

        // One that asks for permission goes hands-free already; one whose mode isn't known always takes Face ID.
        for (mode, notice) in [(PermissionMode.plan, CallModel.Notice.none), (nil, .confirmEach)] {
            let model = demo(mode: mode)
            let fake = GrantLine()
            let call = try await dial(model, fake)
            XCTAssertEqual(fake.reasons, [nil], "\(String(describing: mode))")
            XCTAssertFalse(call.handsFree)
            XCTAssertEqual(call.notice, notice)
            call.end()
        }
    }

    func testDeclinedOrAnOldMacTheCallConfirmsEachInstruction() async throws {
        let model = demo(mode: .bypassPermissions)
        let declined = GrantLine()
        declined.grants = false
        let call = try await dial(model, declined)
        XCTAssertEqual(declined.reasons.count, 1)
        XCTAssertNotNil(declined.reasons.first.flatMap { $0 })
        XCTAssertFalse(call.handsFree)
        XCTAssertEqual(call.notice, .confirmEach)
        call.end()

        let older = demo(mode: .bypassPermissions)
        let old = GrantLine()
        old.takesHandsFree = false
        let oldCall = try await dial(older, old)
        XCTAssertEqual(old.reasons, [nil], "never asked for Face ID it can't use")
        XCTAssertEqual(oldCall.notice, .confirmEach)
        // An update that says hands-free can't turn it on: only the start's answer does.
        old.told.yield(update())
        old.told.yield(update(proposal("p1", "Run the full check.")))
        try await until("on the card") { oldCall.handoff?.proposal.id == "p1" }
        XCTAssertEqual(oldCall.handoff?.asks, true)
        XCTAssertTrue(old.decisions.isEmpty)
        oldCall.end()
    }

    func testUnderTheGrantWhatTheHostCoversGoesWithoutATapAndNothingElseDoes() async throws {
        let model = demo(mode: .bypassPermissions)
        let fake = GrantLine()
        let call = try await dial(model, fake)
        // The host says it covers this one: it goes as the call's own reply, nobody tapping Send.
        let first = proposal("p1", "Run the full check.")
        fake.told.yield(update(first))
        try await until("sent") { fake.decisions == [true] }
        XCTAssertEqual(bubbles(first.text, in: model), 1)
        XCTAssertEqual(call.notice, .sendsFree, "said for as long as the grant holds, card or not")
        try await until("answered") { call.handoffState == .queued || call.handoffState == .read }

        // One the host doesn't cover (nothing new heard from the caller): waits for Send, which asks for Face ID.
        fake.told.yield(update(proposal("p2", "Then push to main.", handsFree: false)))
        try await until("on the card") { call.handoff?.proposal.id == "p2" }
        XCTAssertEqual(call.handoff?.asks, true)
        // A shell command never goes untapped, whatever the host says.
        fake.told.yield(update(proposal("p3", "!rm -rf build")))
        try await until("on the card") { call.handoff?.proposal.id == "p3" }
        XCTAssertEqual(call.handoff?.asks, true)
        XCTAssertEqual(fake.decisions, [true])
        call.end()
    }

    /// Sent no sooner than proposed, as the host checks: a stop never goes hands-free, nor one for after the turn that the
    /// session would take as a steer.
    func testAStopOrAnAfterTurnThatWouldSteerWaitsForATap() async throws {
        XCTAssertTrue(CallModel.sendsAsProposed(.now, sends: .steer))
        XCTAssertTrue(CallModel.sendsAsProposed(.afterTurn, sends: .afterTurn))
        XCTAssertTrue(CallModel.sendsAsProposed(.afterTurn, sends: nil))
        XCTAssertFalse(CallModel.sendsAsProposed(.afterTurn, sends: .steer))
        XCTAssertFalse(CallModel.sendsAsProposed(.afterTurn, sends: .nextStep))
        XCTAssertFalse(CallModel.sendsAsProposed(.restart, sends: .interrupt))
        XCTAssertFalse(CallModel.sendsAsProposed(CallDelivery(rawValue: "later"), sends: nil))

        let model = demo(mode: .bypassPermissions)
        let fake = GrantLine()
        let call = try await dial(model, fake)
        fake.told.yield(update(CallProposal(id: "p1", text: "Start over.", delivery: .restart, seen: "t1", handsFree: true)))
        try await until("on the card") { call.handoff?.proposal.id == "p1" }
        XCTAssertEqual(call.handoff?.asks, true)
        XCTAssertTrue(fake.decisions.isEmpty)
        call.end()
    }

    /// The host ended the grant (the session's mode changed, say) and said so before the start's answer arrived: the
    /// answer's "hands-free" is out of date, and the phone never says it sends without confirming.
    func testAGrantTheHostEndedBeforeTheAnswerArrivedNeverShows() async throws {
        let model = demo(mode: .bypassPermissions)
        let fake = GrantLine()
        let call = CallModel(sessionID: DemoData.ID.ship, macID: model.macID, model: model)
        let ended = update(proposal("p1", "Run the full check.", handsFree: false), handsFree: false)
        fake.beforeAnswer = { [weak self] in
            fake.told.yield(ended)
            try await self?.until("the host's word first") { call.handoff?.proposal.id == "p1" }
        }
        call.dial { .success(fake.line) }
        try await until("answered") { fake.answered }
        fake.beforeAnswer = nil
        fake.heard.yield(.connected)
        try await until("live") { call.state.isLive }
        XCTAssertFalse(call.handsFree)
        XCTAssertEqual(call.notice, .confirmEach)
        XCTAssertEqual(call.handoff?.asks, true)
        XCTAssertTrue(fake.decisions.isEmpty)
        call.end()
    }

    func testTappingTheNoticeEndsTheGrantForTheRestOfTheCall() async throws {
        let model = demo(mode: .bypassPermissions)
        let fake = GrantLine()
        let call = try await dial(model, fake)
        call.confirmEachFromNow()
        XCTAssertEqual(fake.stops, 1, "the host hears at once")
        XCTAssertFalse(call.handsFree)
        XCTAssertEqual(call.notice, .confirmEach)
        call.confirmEachFromNow()
        XCTAssertEqual(fake.stops, 1)
        // The host's late word that it still holds changes nothing: it waits on the card.
        fake.told.yield(update(proposal("p1", "Run the full check.")))
        try await until("on the card") { call.handoff?.proposal.id == "p1" }
        XCTAssertEqual(call.handoff?.asks, true)
        XCTAssertFalse(call.handsFree)
        XCTAssertTrue(fake.decisions.isEmpty)
        call.end()
    }

    func testTheHostEndingItOrAModeThePhoneCantReadPutsEachBackOnTheCard() async throws {
        let model = demo(mode: .bypassPermissions)
        let fake = GrantLine()
        let call = try await dial(model, fake)
        // The host ended it (its mode went unreadable on the Mac, say): what it proposed waits for Send.
        fake.told.yield(update(proposal("p1", "Run the full check.", handsFree: false), handsFree: false))
        try await until("on the card") { call.handoff?.proposal.id == "p1" }
        XCTAssertFalse(call.handsFree)
        XCTAssertEqual(call.handoff?.asks, true)
        XCTAssertEqual(call.notice, .confirmEach)
        call.end()

        // The phone can't read the mode any more: nothing goes untapped, whatever the host says, and it says so.
        let other = demo(mode: .bypassPermissions)
        let second = GrantLine()
        let secondCall = try await dial(other, second)
        var rows = other.sessions.sessions
        if let index = rows.firstIndex(where: { $0.id == DemoData.ID.ship }) { rows[index].settings = nil }
        other.sessions.replace(rows, finished: [:])
        XCTAssertEqual(secondCall.notice, .confirmEach)
        second.told.yield(update(proposal("p1", "Run the full check.")))
        try await until("on the card") { secondCall.handoff?.proposal.id == "p1" }
        XCTAssertEqual(secondCall.handoff?.asks, true)
        XCTAssertTrue(second.decisions.isEmpty)
        secondCall.end()
        try await until("over") { secondCall.state.isOver }
        XCTAssertFalse(secondCall.handsFree, "never past the call")
    }

    func testTheDemoCallTakesTheGrantForScreenshots() async throws {
        let model = demo(mode: .bypassPermissions)
        let session = DemoData.ID.ship
        let call = CallModel(sessionID: session, macID: model.macID, model: model)
        let demo = DemoCall(session: session, model: model, call: call, beat: .milliseconds(2))
        demo.grants = true
        call.dial { .success(CallLine(transport: demo, host: demo)) }
        try await until("sent without a tap") { demo.answer == .sent }
        XCTAssertTrue(demo.handsFree)
        XCTAssertEqual(call.notice, .sendsFree)
        XCTAssertEqual(model.transcripts.outgoing[session]?.last?.text, DemoCall.proposal.text)
        call.confirmEachFromNow()
        XCTAssertFalse(demo.handsFree)
        call.end()
        try await until("ended") { call.state.isOver }
    }
}
