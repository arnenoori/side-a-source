import SideAProtocol
import XCTest
@testable import SideARemote

@MainActor
final class SessionRowContentTests: XCTestCase {
    private func session(_ id: String = "s", status: SessionStatus = .working, project: String = "side-a", account: String? = "Work",
                         model: String? = "opus", agent: AgentProvider = .claude, step: String? = nil, flag: SessionFlag? = nil,
                         requests: [RequestID] = []) -> RemoteSession {
        RemoteSession(id: id, agent: agent, title: "Fix the sync test", project: project, accountName: account, model: model,
                      status: status, statusAt: 1_000, step: step, flag: flag, openRequests: requests)
    }

    private func request(_ action: IslandAction, id: RequestID = "r") -> RemoteRequest {
        RemoteRequest(id: id, sessionID: "s", agent: .claude, tool: "Bash", action: action, risk: .normal, answers: [.allow, .deny],
                      title: "Fix the sync test", arrivedAt: 1_000)
    }

    private func fact(_ session: RemoteSession, request: RemoteRequest? = nil, snooze: SessionSnooze? = nil,
                      lastReply: String? = nil) -> RowFact? {
        RowFact.of(session, request: request, attention: nil, moving: nil, snooze: snooze, lastReply: lastReply)
    }

    // MARK: Glyph

    func testWorkInProgressSweepsAndAStallHasItsOwnRing() {
        XCTAssertEqual(RowGlyph(session(), request: nil, attention: false), .working)
        XCTAssertEqual(RowGlyph(session(status: .starting), request: nil, attention: false), .working)
        XCTAssertEqual(RowGlyph(session(flag: SessionFlag(kind: .stuck, text: "No progress for 12 min")), request: nil, attention: false), .stalled)
        XCTAssertEqual(RowGlyph(session(flag: SessionFlag(kind: .loop, text: "Repeated the same step 3 times")), request: nil, attention: false), .stalled)
        XCTAssertEqual(RowGlyph(session(flag: SessionFlag(kind: .bloated, text: "Context is 192k tokens")), request: nil, attention: false), .working,
                       "a big context is the gauge's to show, not a stall")
    }

    func testWhatWaitsForYouSaysWhatItWaitsFor() {
        let question = request(.question([IslandQuestion(question: "Where?", header: "Storage", options: [], multiSelect: false)]))
        XCTAssertEqual(RowGlyph(session(status: .waiting, requests: ["r"]), request: question, attention: false), .question)
        XCTAssertEqual(RowGlyph(session(status: .waiting, requests: ["r"]), request: request(.command("swift test")), attention: false), .approval)
        XCTAssertEqual(RowGlyph(session(), request: nil, attention: true), .attention, "a hosted screen waiting for a person")
        XCTAssertEqual(RowGlyph(session(status: .waiting), request: nil, attention: false), .attention)
    }

    func testFinishedWorkIsQuietAndAnUnknownStateIsNeutral() {
        XCTAssertEqual(RowGlyph(session(status: .finished), request: nil, attention: false), .ready)
        XCTAssertEqual(RowGlyph(session(status: .idle), request: nil, attention: false), .idle)
        XCTAssertEqual(RowGlyph(session(status: .unknown), request: nil, attention: false), .stopped)
        XCTAssertEqual(RowGlyph(session(status: .exited), request: nil, attention: false), .stopped)
        var failed = session(status: .idle)
        failed.failure = SessionFailure(kind: .contextFull, message: "The conversation is too long", retryable: false)
        XCTAssertEqual(RowGlyph(failed, request: nil, attention: false), .failed)
        failed.failure = SessionFailure(kind: .transient, message: "Overloaded", retryable: true)
        XCTAssertEqual(RowGlyph(failed, request: nil, attention: false), .idle, "a failure another try gets past isn't one")
    }

    func testEveryGlyphHasAName() {
        let all: [RowGlyph] = [.working, .stalled, .question, .approval, .attention, .ready, .idle, .stopped, .failed]
        XCTAssertEqual(Set(all.map(\.title)).count, all.count, "VoiceOver tells each state apart")
    }

    // MARK: Second line

    func testTheSecondLineIsTheOneFactThatMattersNow() {
        let command = fact(session(status: .waiting, step: "Running swift test", requests: ["r"]), request: request(.command("swift test --filter Sync")))
        XCTAssertEqual(command?.text, "swift test --filter Sync")
        XCTAssertEqual(command?.tone, .needsYou)
        XCTAssertEqual(command?.code, true)
        XCTAssertEqual(command?.lines, 2)

        var failed = session(status: .idle, step: "Edited 4 files")
        failed.failure = SessionFailure(kind: .signedOut, message: "Signed out of Claude", retryable: false)
        XCTAssertEqual(fact(failed)?.tone, .failure)
        XCTAssertEqual(fact(failed)?.text, "Signed out of Claude")

        let working = fact(session(step: "Running swift build"))
        XCTAssertEqual(working, RowFact(text: "Running swift build"))
        XCTAssertEqual(fact(session(status: .finished), lastReply: "The spec is in docs."), RowFact(text: "The spec is in docs."))
        XCTAssertNil(fact(session(status: .idle)), "nothing to say leaves the row one line")
    }

    func testAContextWarningGivesWayToTheStep() {
        let bloated = session(step: "Running npm run build", flag: SessionFlag(kind: .bloated, text: "Context is 192k tokens"))
        XCTAssertEqual(fact(bloated)?.text, "Running npm run build")
        let failing = session(step: "Running npm test", flag: SessionFlag(kind: .failing, text: "4 failed steps in a row"))
        XCTAssertEqual(fact(failing)?.tone, .failure)
    }

    func testAMessageTheAgentNeverGotIsAFailure() {
        let unsent = fact(session(flag: SessionFlag(kind: .unsent, text: "Didn't reach Codex: \"Also page when the TLS check fails\"")))
        XCTAssertEqual(unsent?.tone, .failure, "it won't arrive by itself")
        XCTAssertEqual(unsent?.lines, 2)
    }

    func testAWaitingMessageAndRunningChecksDontShareAnIcon() {
        var mailed = session(step: "Running swift test")
        mailed.mail = MailState(kind: .note, at: 0)
        XCTAssertEqual(fact(mailed)?.text, "Message waiting")
        XCTAssertNotEqual(fact(mailed)?.symbol, PullRequest(url: "https://example.com/1", number: 1, checks: .pending).symbol)
        mailed.mail = MailState(kind: .stop, at: 0)
        XCTAssertEqual(fact(mailed)?.symbol, "pause.circle")
    }

    func testAStallReadsLikeTheRowsClock() {
        XCTAssertEqual(RowFact.stalled("No progress for 14633 min"), "No progress for 10d")
        XCTAssertEqual(RowFact.stalled("No progress for 12 min"), "No progress for 12m")
        XCTAssertEqual(RowFact.stalled("No progress for 125 min"), "No progress for 2h 5m")
        XCTAssertEqual(RowFact.stalled("Stuck on a prompt"), "Stuck on a prompt", "words the Mac may say some other way pass through")
        XCTAssertEqual(fact(session(flag: SessionFlag(kind: .stuck, text: "No progress for 14633 min")))?.text, "No progress for 10d")
    }

    func testASnoozedRowSaysUntilWhen() {
        let snooze = SessionSnooze(choice: .hour, until: 1_000_000, at: 0)
        XCTAssertEqual(fact(session(status: .finished), snooze: snooze)?.symbol, "moon.zzz")
    }

    // MARK: Metadata

    func testOneAccountAndOneModelSayNothing() {
        let sessions = (0..<5).map { session("s\($0)", project: ["shop", "side-a", "notes"][$0 % 3], account: "alex", model: "claude-fable-5") }
            + [session("plain", project: "side-a", account: "alex", model: nil)]
        let context = RowContext(sessions)
        XCTAssertEqual(context.metadata(sessions[0], title: "Fix the sync test", under: .project), "")
        XCTAssertEqual(context.metadata(sessions[5], title: "Fix the sync test", under: .project), "")
        XCTAssertEqual(context.metadata(sessions[0], title: "Fix the sync test", under: .none), "shop", "with no subheader the project tells them apart")
    }

    func testSeveralAccountsAreNamedUnlessTheSubheaderDoes() {
        let sessions = [session("a", account: "Work"), session("b", account: "Personal")]
        let context = RowContext(sessions)
        XCTAssertEqual(context.metadata(sessions[0], title: "Fix the sync test", under: .project), "Work")
        XCTAssertEqual(context.metadata(sessions[0], title: "Fix the sync test", under: .account), "")
        XCTAssertEqual(context.metadata(sessions[0], title: "side-a", under: .none), "Work", "a project the title already says")
    }

    func testOnlyTheOddModelOutIsNamed() {
        let sessions = [session("a", model: "claude-fable-5"), session("b", model: "claude-fable-5"), session("c", model: "claude-opus-5-5"),
                        session("d", model: "gpt-5-codex", agent: .codex)]
        let context = RowContext(sessions)
        XCTAssertEqual(context.metadata(sessions[0], title: "Fix the sync test", under: .project), "")
        XCTAssertEqual(context.metadata(sessions[2], title: "Fix the sync test", under: .project), "Opus")
        XCTAssertEqual(context.metadata(sessions[3], title: "Fix the sync test", under: .project), "", "Codex's one model is its usual one")
        XCTAssertTrue(context.agents)
        let crowded = RowContext([session("a", project: "side-a", account: "Work", model: "opus"),
                                  session("b", project: "site", account: "Personal", model: "sonnet")])
        XCTAssertEqual(crowded.metadata(session("a", project: "side-a", account: "Work", model: "opus"), title: "t", under: .none), "side-a · Work",
                       "two facts at most, the model last")

        let split = RowContext([session("a", model: "opus"), session("b", model: "sonnet")])
        XCTAssertEqual(split.metadata(session("a", model: "opus"), title: "Fix the sync test", under: .project), "opus",
                       "with no model most use, each row names its own")
        XCTAssertFalse(RowContext([session("a"), session("b")]).agents)
    }

    // MARK: Gauge and clock

    func testTheGaugeShowsOnlyAContextWorthAGlance() {
        var small = session()
        small.contextPercent = 18
        XCTAssertNil(RowContextMeter(small))
        var half = session()
        half.contextPercent = 62
        XCTAssertEqual(RowContextMeter(half)?.text, "62%")
        let bloated = RemoteSession(id: "b", agent: .claude, title: "t", project: "p", status: .working, context: 192_000,
                                    flag: SessionFlag(kind: .bloated, text: "Context is 192k tokens"))
        XCTAssertEqual(RowContextMeter(bloated)?.text, "192k tokens", "without a window the Mac's own count, with its unit")
        XCTAssertEqual(RowContextMeter(bloated)?.percent, nil)
        XCTAssertEqual(RowContextMeter(bloated)?.warns, true, "a count only shows past the Mac's warning")
        XCTAssertEqual(RowContextMeter(bloated)?.spoken, "Context 192k tokens, past the size the Mac warns about")
        XCTAssertEqual(RowContextMeter(half)?.warns, false)
        XCTAssertEqual(RowContextMeter(half)?.spoken, "Context 62% full")
        var full = session()
        full.contextPercent = 91
        XCTAssertEqual(RowContextMeter(full)?.warns, true)
        XCTAssertEqual(RowContextMeter(full)?.spoken, "Context 91% full, nearly full")
    }

    func testAHandoffAndADevServerShowOnTheRow() {
        XCTAssertEqual(RowMarks.handoff(.codex), "from Codex")
        XCTAssertNil(RowMarks.handoff(nil))
        var served = session()
        XCTAssertNil(RowMarks.ports(served))
        served.ports = [ListeningPort(port: 3000, process: "node")]
        XCTAssertEqual(RowMarks.ports(served), ":3000")
        served.ports?.append(ListeningPort(port: 5173, process: "vite"))
        XCTAssertEqual(RowMarks.ports(served), ":3000 +1")
    }

    func testWorkCountsUpAndRestSaysHowLongAgo() {
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(RowTime.text(.working, since: start, now: start.addingTimeInterval(12)), "12s")
        XCTAssertEqual(RowTime.text(.working, since: start, now: start.addingTimeInterval(14 * 60)), "14m")
        XCTAssertEqual(RowTime.text(.stalled, since: start, now: start.addingTimeInterval(11 * 86_400)), "11d")
        XCTAssertEqual(RowTime.text(.ready, since: start, now: start.addingTimeInterval(12)), "now")
        XCTAssertEqual(RowTime.text(.working, since: start, now: start.addingTimeInterval(-30)), "now", "a start after the last word heard")
        XCTAssertTrue(RowTime.needsSeconds(.working, since: start, now: start.addingTimeInterval(30)))
        XCTAssertFalse(RowTime.needsSeconds(.working, since: start, now: start.addingTimeInterval(90)), "past a minute the ten-second tick is enough")
        XCTAssertFalse(RowTime.needsSeconds(.ready, since: start, now: start.addingTimeInterval(5)))
        XCTAssertEqual(RowTime.text(.working, since: start, now: start.addingTimeInterval(12), live: false), "now",
                       "no seconds counting while the Mac is out of reach")
        XCTAssertEqual(RowTime.text(.working, since: start, now: start.addingTimeInterval(6 * 60), live: false), "6m",
                       "read against now, not the Mac's last word")
    }

    func testAReconnectOnReturnDoesntFlashTheList() {
        XCTAssertNil(ListFade.delay(.live))
        XCTAssertNil(ListFade.delay(.connecting))
        XCTAssertEqual(ListFade.delay(.reconnecting(since: .now)), .seconds(2), "past the reconnect every return to the app makes")
        XCTAssertEqual(ListFade.delay(.offline(.macAsleep)), .zero, "a reason the Mac gave shows at once")
    }

    // MARK: Connection capsule

    func testTheCapsuleOffersTheOneActionThatFits() {
        XCTAssertNil(ConnectionNotice(.live, mac: "Mac"))
        XCTAssertNil(ConnectionNotice(.connecting, mac: "Mac"), "a first try says nothing yet")
        XCTAssertEqual(ConnectionNotice(.reconnecting(since: .now), mac: "Mac")?.title, "Reconnecting…")
        XCTAssertNil(ConnectionNotice(.reconnecting(since: .now), mac: "Mac")?.action, "nothing to press while it tries")
        let stuck = ConnectionNotice(.offline(.notResponding), mac: "Mac")
        XCTAssertEqual(stuck?.title, "Side A isn't responding")
        XCTAssertEqual(stuck?.detail, .hint("Quit and reopen it on Mac"), "the fix is on the Mac")
        XCTAssertNil(stuck?.action, "the phone keeps trying by itself")
        XCTAssertEqual(ConnectionNotice(.offline(.macUnreachable), mac: "Mac")?.detail, .hint("It may be asleep or Side A is closed"))
        XCTAssertEqual(ConnectionNotice(.reconnecting(since: .now), mac: "Mac")?.detail, .age)
        XCTAssertEqual(ConnectionNotice(.live, mac: "Mac", needsKeys: true)?.detail, ConnectionNotice.Detail.none)
        XCTAssertEqual(ConnectionNotice(.offline(.macAsleep), mac: "Mac")?.action, .tryAgain)
        XCTAssertEqual(ConnectionNotice(.offline(.tailscaleOff), mac: "Mac")?.action, .openTailscale)
        XCTAssertEqual(ConnectionNotice(.offline(.revoked), mac: "Mac")?.action, .pairAgain)
        XCTAssertEqual(ConnectionNotice(.offline(.keyChanged), mac: "Mac")?.action, .pairAgain)
        XCTAssertEqual(ConnectionNotice(.offline(.appOutdated), mac: "Mac")?.action, .updateApp)
        XCTAssertNil(ConnectionNotice(.offline(.noNetwork), mac: "Mac")?.action)
        XCTAssertEqual(ConnectionNotice(.live, mac: "Mac", needsKeys: true)?.action, .pairAgain)
        for reason: MacConnection.Offline in [.macUnreachable, .macAsleep, .notResponding, .tailscaleOff, .noNetwork] {
            XCTAssertNotEqual(ConnectionNotice(.offline(reason), mac: "Mac")?.action, .pairAgain, "\(reason) doesn't need a new pairing")
        }
    }

    func testTheCapsuleAndTheBannersShowOneSymbolForEachReason() {
        let reasons: [MacConnection.Offline] = [.tailscaleOff, .macUnreachable, .macAsleep, .relayRefused, .noNetwork, .revoked, .keyChanged,
                                                .incompatible(installed: nil), .incompatible(installed: "0.5.1"), .appOutdated, .notResponding]
        for reason in reasons {
            XCTAssertEqual(ConnectionNotice(.offline(reason), mac: "Mac")?.symbol, reason.symbol, "\(reason)")
        }
        for reason: MacConnection.Offline in [.incompatible(installed: nil), .appOutdated] {
            XCTAssertEqual(reason.symbol, "arrow.down.circle", "\(reason) is an update, not a lost connection")
        }
        XCTAssertEqual(MacConnection.Offline.keyChanged.symbol, "key.slash")
        XCTAssertEqual(MacConnection.Offline.revoked.symbol, "iphone.slash")
    }
}
