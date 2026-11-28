import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// Which action each refusal's Not-sent line gets, and that the refusal travels with the unsent words.
@MainActor
final class UnsentLineTests: XCTestCase {
    private typealias Context = UnsentLine.Context

    private static let olderContinue = "This session isn't running. Continue it in Side A Remote to reply."

    private func refusal(_ code: ErrorCode = .cannotDeliver, _ hint: String? = nil) -> ReplyRefusal {
        ReplyRefusal(APIError(code: code, message: "m", details: hint.map { ["hint": $0] }))
    }

    private func line(_ reason: String = "Why.", _ refusal: ReplyRefusal?, _ now: Context = Context()) -> UnsentLine {
        UnsentLine.decide(reason: reason, refusal: refusal, now)
    }

    // MARK: continueOnPhone

    func testAContinueRefusalOffersContinueOnThisDeviceAndNotTheMacsSentence() {
        let continues = Context(continues: true)
        XCTAssertEqual(line(Self.olderContinue, refusal(.cannotDeliver, "continueOnPhone"), continues), UnsentLine(action: .continueOnPhone))
        XCTAssertEqual(UnsentLine.Action.continueOnPhone.title, "Continue on \(ThisDevice.kind)")
        // A tmux or Ghostty session also takes typed replies, so Send alone wouldn't have moved it; the hint is what says to.
        XCTAssertEqual(line(Self.olderContinue, refusal(.cannotDeliver, "continueOnPhone"), Context(continues: true, sendContinues: false)).action,
                       .continueOnPhone)
    }

    func testAContinueRefusalRetriesOnceTheSessionTakesARepliesAnotherWay() {
        let continueRefused = refusal(.cannotDeliver, "continueOnPhone")
        XCTAssertEqual(line(Self.olderContinue, continueRefused, Context(hosted: true)), UnsentLine(action: .retry), "moved into Side A since")
        XCTAssertEqual(line(Self.olderContinue, continueRefused, Context(idle: false)), UnsentLine(action: .retry), "working again: a note gets through")
    }

    func testAContinueRefusalThatCantContinueSaysWhereToReply() {
        let stuck = line(Self.olderContinue, refusal(.cannotDeliver, "continueOnPhone"), Context(mac: "Studio"))
        XCTAssertEqual(stuck, UnsentLine(detail: "Reply from its terminal on Studio."))
    }

    func testAContinueRefusalForASessionThatEndedResumesItOrOffersNothing() {
        let continueRefused = refusal(.cannotDeliver, "continueOnPhone")
        XCTAssertEqual(line(Self.olderContinue, continueRefused, Context(listed: false, resumes: true)).action, .resume)
        XCTAssertEqual(line(Self.olderContinue, continueRefused, Context(listed: false)), UnsentLine(detail: ReplyRefusal.continueReason))
    }

    func testTheMacsContinueSentenceNeverShowsOnThePhone() {
        let contexts = [Context(), Context(listed: false), Context(listed: false, resumes: true), Context(hosted: true), Context(idle: false),
                        Context(continues: true), Context(sendContinues: true), Context(terminal: "sa-1")]
        for now in contexts {
            for refusal in [refusal(.cannotDeliver, "continueOnPhone"), nil] {
                let shown = line(Self.olderContinue, refusal, now).detail ?? ""
                XCTAssertFalse(shown.contains("Side A Remote"), "\(now) \(String(describing: refusal)): \(shown)")
            }
        }
    }

    // MARK: setup, tmux

    func testSetupShowsTheMacsWordsAndNoDeadRetry() {
        let setup = refusal(.cannotDeliver, "setup")
        for now in [Context(), Context(sendContinues: true), Context(listed: false, resumes: true), Context(continues: true)] {
            XCTAssertEqual(line("Install tmux 3.4 or later on the Mac.", setup, now), UnsentLine(detail: "Install tmux 3.4 or later on the Mac."))
        }
        XCTAssertNil(line("Hosted sessions need tmux 3.4 or later (brew install tmux).", refusal(.tmuxMissing), Context(listed: false, resumes: true)).action)
    }

    // MARK: composerBusy, alreadyLive

    func testABusyPromptOpensTheTerminalOrOffersNothing() {
        let busy = refusal(.cannotDeliver, "composerBusy")
        let reason = "Something is already typed in that session's prompt."
        XCTAssertEqual(line(reason, busy, Context(hosted: true, terminal: "sa-1")), UnsentLine(detail: reason, action: .openTerminal("sa-1")))
        XCTAssertEqual(UnsentLine.Action.openTerminal("sa-1").title, "Open Terminal")
        XCTAssertEqual(line(reason, busy, Context(hosted: true)), UnsentLine(detail: reason), "no terminal on this phone: nothing that can only fail")
    }

    func testAlreadyRunningRetriesWhileListedAndOtherwiseResumesOrWaits() {
        let live = refusal(.cannotDeliver, "alreadyLive")
        XCTAssertEqual(line("That session is already running.", live, Context(hosted: true)).action, .retry)
        XCTAssertEqual(line("That session is already running.", live, Context(listed: false, resumes: true)).action, .resume)
        XCTAssertNil(line("That session is already running.", live, Context(listed: false)).action)
    }

    // MARK: a session the Mac doesn't know

    func testNotFoundResumesWhenItCanAndNeverRetries() {
        let gone = refusal(.sessionNotFound)
        let reason = "That session isn't running on the Mac any more."
        XCTAssertEqual(line(reason, gone, Context(resumes: true)), UnsentLine(detail: reason, action: .resume), "still listed here, gone there")
        XCTAssertEqual(line(reason, gone, Context()), UnsentLine(detail: reason))
        XCTAssertEqual(line(reason, gone, Context(listed: false, resumes: true)).action, .resume)
        XCTAssertNil(line(reason, gone, Context(listed: false)).action)
        XCTAssertEqual(UnsentLine.Action.resume.title, "Resume")
    }

    func testAnEndedSessionResumesWhateverTheRefusal() {
        XCTAssertEqual(line("The session ended before this could go.", nil, Context(listed: false, resumes: true)),
                       UnsentLine(detail: "The session ended before this could go.", action: .resume))
        XCTAssertNil(line("The session ended before this could go.", nil, Context(listed: false)).action)
        XCTAssertEqual(line("It ended on the Mac but didn't start again here.", refusal(ErrorCode(rawValue: "not_resumed"), "tryAgain"),
                            Context(listed: false, resumes: true)).action, .resume)
    }

    // MARK: the ones a retry can get through

    func testRefusalsThatPassRetry() {
        for refused in [refusal(.cannotDeliver, "tryAgain"), refusal(.cannotDeliver, "notIdle"), refusal(.cannotDeliver, "queueFull"),
                        refusal(.cannotDeliver), refusal(.sessionWaiting), refusal(.sessionMovedOn), refusal(.cannotDeliver, "someFutureHint"), nil] {
            XCTAssertEqual(line("Why.", refused), UnsentLine(detail: "Why.", action: .retry), String(describing: refused))
        }
        XCTAssertEqual(UnsentLine.Action.retry.title, "Retry")
    }

    func testARetryThatWouldMoveTheSessionSaysSo() {
        XCTAssertEqual(line("Side A can't get this to the session right now.", refusal(.cannotDeliver), Context(continues: true, sendContinues: true)),
                       UnsentLine(detail: "Side A can't get this to the session right now.", action: .continueOnPhone))
    }

    // MARK: the refusal itself

    func testARefusalReadsItsCodeAndHint() {
        let error = APIError(code: .cannotDeliver, message: "m", details: ["hint": "composerBusy"])
        XCTAssertEqual(ReplyRefusal(error), ReplyRefusal(code: .cannotDeliver, hint: .composerBusy))
        XCTAssertEqual(ReplyRefusal(thrown: RemoteFailure(status: 409, error: error)), ReplyRefusal(code: .cannotDeliver, hint: .composerBusy))
        XCTAssertEqual(ReplyRefusal(error) as ReplyRefusal?, ReplyRefusal(code: .cannotDeliver, hint: .composerBusy))
        XCTAssertEqual(ReplyRefusal(OutboxOutcome.failed(error)), ReplyRefusal(code: .cannotDeliver, hint: .composerBusy))
        XCTAssertNil(ReplyRefusal(OutboxOutcome.notDelivered))
        XCTAssertNil(ReplyRefusal(nil as OutboxOutcome?))
        XCTAssertNil(ReplyRefusal(thrown: URLError(.timedOut)), "a continue that timed out was never refused")
        XCTAssertNil(ReplyRefusal(APIError(code: .notFound, message: "m")).hint)
    }

    func testTheContinueSentenceIsThePhonesOwnAndReadBackAfterARelaunch() {
        let continueRefused = refusal(.cannotDeliver, "continueOnPhone")
        XCTAssertEqual(continueRefused.said(Self.olderContinue), ReplyRefusal.continueReason)
        XCTAssertEqual(refusal(.cannotDeliver, "composerBusy").said("Busy."), "Busy.")
        XCTAssertEqual(ReplyRefusal.restored(Self.olderContinue)?.hint, .continueOnPhone)
        XCTAssertEqual(ReplyRefusal.restored(ReplyRefusal.continueReason + " Some of it may have reached the Mac already.")?.hint, .continueOnPhone)
        XCTAssertNil(ReplyRefusal.restored("No."))
    }

    // MARK: whether it can move

    private func model(_ sessions: [RemoteSession]) -> AppModel {
        AppModel(mac: MacConnection(name: "Mac", state: .live, lastSeen: .now), sessions: SessionsStore(sessions),
                 requests: RequestsStore([]), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                 history: HistoryStore([]), isDemo: true, paired: true)
    }

    private func row(_ id: String, status: SessionStatus = .idle, hosted: String? = nil, abilities: Set<SessionAbility>) -> RemoteSession {
        RemoteSession(id: id, conversationID: id, agent: .claude, title: id, project: "p", status: status, hosted: hosted, abilities: abilities)
    }

    func testASessionInTmuxCanContinueThoughSendTypesIntoIt() {
        let model = model([
            row("tmux", abilities: [.replyTyped, .continueOnPhone]),
            row("terminal", status: .finished, abilities: [.continueOnPhone]),
            row("working", status: .working, abilities: [.replyTyped, .continueOnPhone]),
            row("hosted", hosted: "sa-1", abilities: [.type, .continueOnPhone]),
            row("no tmux on the Mac", abilities: [.replyTyped]),
        ])
        XCTAssertTrue(model.canContinue("tmux"))
        XCTAssertFalse(model.needsContinue("tmux"), "Send still types into its pane")
        XCTAssertTrue(model.canContinue("terminal"))
        XCTAssertTrue(model.needsContinue("terminal"))
        XCTAssertFalse(model.canContinue("working"))
        XCTAssertFalse(model.canContinue("hosted"))
        XCTAssertFalse(model.canContinue("no tmux on the Mac"))
        XCTAssertFalse(model.canContinue("gone"))
    }

    // MARK: through the flights

    private final class Silent: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private let endpoint = Endpoint(macID: "unsent", baseURL: URL(string: "https://100.64.0.9:47800")!, serverKeyHash: "k", name: "Studio")

    private func outbox() throws -> Outbox {
        try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("unsent-\(UUID().uuidString).sqlite"))
    }

    private func link(_ outbox: Outbox) async throws -> (LiveLink, AppModel) {
        let model = AppModel.unpaired()
        let link = LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox, transport: Silent())
        link.attach(model)
        try await eventually("unpaired") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }
        return (link, model)
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    func testARefusedReplyKeepsItsHintAndThePhonesOwnWords() async throws {
        let outbox = try outbox()
        let (link, model) = try await link(outbox)
        let turn = model.transcripts.send("Run the tests", to: "s")
        link.flights.reply(turn.text, turn: turn.id, to: "s", mode: .auto)
        try await eventually("queued") { await !outbox.items(for: "unsent").isEmpty }
        let item = await outbox.items(for: "unsent")[0]
        try await eventually("in flight") { await outbox.flights(for: "unsent")[item.id]?.phase == .queued(resigned: false) }

        var state = link.state
        state.outcomes[item.id] = .failed(APIError(code: .cannotDeliver, message: Self.olderContinue, details: ["hint": "continueOnPhone"]))
        link.apply(state)
        let unsent = try XCTUnwrap(model.transcripts.unsent["s"])
        XCTAssertEqual(unsent.refusal, ReplyRefusal(code: .cannotDeliver, hint: .continueOnPhone))
        XCTAssertEqual(unsent.reason, ReplyRefusal.continueReason)
        XCTAssertEqual(model.transcripts.drafts["s"], "Run the tests")
        try await eventually("kept on disk") { await outbox.flights(for: "unsent")[item.id]?.isUnsent == true }
        let saved = await outbox.flights(for: "unsent")[item.id]
        XCTAssertEqual(saved?.phase, .unsent(reason: ReplyRefusal.continueReason), "a relaunch shows the phone's words too")
    }

    func testAnOlderUnsentFlightReadBackAfterARelaunchStillOffersContinue() async throws {
        let outbox = try outbox()
        await outbox.setFlight(ReplyFlight(session: "s", turn: "t", body: RemoteReply(text: "Before the kill"), at: Date.now.timeIntervalSince1970,
                                           phase: .unsent(reason: Self.olderContinue)), item: "old", mac: "unsent")
        let (_, model) = try await link(outbox)
        try await eventually("restored") { model.transcripts.unsent["s"] != nil }
        XCTAssertEqual(model.transcripts.unsent["s"]?.refusal?.hint, .continueOnPhone)
        XCTAssertEqual(model.transcripts.unsent["s"]?.reason, ReplyRefusal.continueReason)
    }

    func testWordsThatWentOnByContinueOrResumeLeaveNoUnsentFlightBehind() async throws {
        let outbox = try outbox()
        await outbox.setFlight(ReplyFlight(session: "s", turn: "t", body: RemoteReply(text: "Old", attachments: ["up1"]), at: Date.now.timeIntervalSince1970,
                                           phase: .unsent(reason: "No.")), item: "old", mac: "unsent")
        await outbox.setFlight(ReplyFlight(session: "w", turn: "t2", body: RemoteReply(text: "Waiting"), at: Date.now.timeIntervalSince1970,
                                           phase: .waiting), item: "waiting", mac: "unsent")
        let (link, model) = try await link(outbox)
        try await eventually("restored") { model.transcripts.unsent["s"] != nil }
        link.flights.release("old")
        link.flights.release("waiting")
        try await eventually("gone from disk") { await outbox.flights(for: "unsent")["old"] == nil }
        XCTAssertNil(link.flights.flights["old"])
        XCTAssertNotNil(link.flights.flights["waiting"], "only an unsent one is released")
        XCTAssertEqual(model.tools.attachments.ready("s"), ["up1"], "its photos wait in the tray for the reply that carries its words")
    }
}
