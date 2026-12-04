import SideAProtocol
import XCTest
@testable import SideARemote

/// Answering from a session row: the row holds its place, shows the answer on its way and then, once the Mac has it, what
/// was sent, then goes; a failed send says so with Retry; and rows that moved ignore Allow and Deny until they've settled. Every test runs on the main actor without
/// awaiting, so the hold's own timer never runs in between: time is the `now` each call is given.
@MainActor
final class AnswerHoldTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(_ id: String, at: Double, request: RequestID? = nil) -> RemoteSession {
        RemoteSession(id: id, conversationID: id, agent: .claude, title: id, project: "app", status: request == nil ? .working : .waiting,
                      statusAt: at, openRequests: request.map { [$0] } ?? [])
    }

    private func request(_ id: RequestID, in session: SessionKey) -> RemoteRequest {
        RemoteRequest(id: id, sessionID: session, agent: .claude, tool: "Bash", action: .command("swift test"), headline: "Allow Bash",
                      risk: .normal, answers: [.allow, .deny], title: session, arrivedAt: 1)
    }

    /// Two rows that need you, "a" listed over "b".
    private func model() -> AppModel {
        let model = AppModel.demo(now: t0)
        model.sessions.replace([session("a", at: 300, request: "ra"), session("b", at: 200, request: "rb"), session("w", at: 100)], finished: [:])
        model.requests.replace(["ra": request("ra", in: "a"), "rb": request("rb", in: "b")])
        return model
    }

    private func listed(_ model: AppModel, _ phase: SessionPhase) -> [String] {
        model.sessions.groups(phase).flatMap(\.rows).map(\.id)
    }

    /// The Mac's next snapshot: the answered session is working again.
    private func macMovesOn(_ model: AppModel) {
        model.sessions.replace([session("a", at: 400), session("b", at: 200, request: "rb"), session("w", at: 100)], finished: [:])
    }

    func testAnAnswerHoldsTheRowInPlaceThenItGoes() throws {
        let model = model()
        let settled = model.sessions.movedAt
        XCTAssertEqual(listed(model, .needsYou), ["a", "b"])
        XCTAssertTrue(model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0))

        XCTAssertNil(model.requests.request("ra"), "sent at once")
        XCTAssertEqual(model.sessions.rows(.needsYou).map(\.id), ["b"], "the session itself has moved on")
        XCTAssertEqual(listed(model, .needsYou), ["a", "b"], "the list keeps the row where it was")
        let hold = try XCTUnwrap(model.sessions.held["a"])
        XCTAssertEqual(model.shown(hold), .allowed)
        XCTAssertEqual(hold.row.openRequests, ["ra"], "the row keeps what it asked")

        macMovesOn(model)
        XCTAssertEqual(listed(model, .needsYou), ["a", "b"], "the Mac's snapshot doesn't move it either")
        XCTAssertEqual(model.sessions.movedAt, settled, "nothing has moved yet")

        model.settleHolds(now: t0.addingTimeInterval(0.79))
        XCTAssertNotNil(model.sessions.held["a"], "the result shows for its beat")
        XCTAssertNil(model.settleHolds(now: t0.addingTimeInterval(0.81)), "nothing left held")
        XCTAssertNil(model.sessions.held["a"])
        XCTAssertEqual(listed(model, .needsYou), ["b"])
        XCTAssertTrue(listed(model, .working).contains("a"))
        XCTAssertNotEqual(model.sessions.movedAt, settled, "the rows under it moved")
    }

    func testADenyShowsDenied() throws {
        let model = model()
        XCTAssertTrue(model.answerFromRow(request("rb", in: "b"), .deny(message: nil), now: t0))
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["b"])), .denied)
        XCTAssertEqual(listed(model, .needsYou), ["a", "b"])
    }

    func testAnAnswerStillOnItsWayIsHeldOnlySoLong() throws {
        let model = model()
        model.transcripts.onRetry = { _ in }
        model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0)
        XCTAssertEqual(model.transcripts.answered["a"]?.first?.delivery, .sending)
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .sending, "nothing claimed before the Mac has it")

        model.settleHolds(now: t0.addingTimeInterval(AnswerHold.sending - 0.1))
        XCTAssertNotNil(model.sessions.held["a"], "held while it may still land")
        model.settleHolds(now: t0.addingTimeInterval(AnswerHold.sending + 0.1))
        XCTAssertNil(model.sessions.held["a"], "never so long that the row looks stale")
    }

    func testAnAnswerWaitingForAMacThatIsAwayKeepsItsRow() throws {
        let model = model()
        model.transcripts.onRetry = { _ in }
        // From offline a reconnect shows at once (from live it would wait out a blip first).
        model.mac.state = .offline(.macUnreachable)
        model.mac.state = .reconnecting(since: t0)
        model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0)
        XCTAssertNotNil(model.settleHolds(now: t0.addingTimeInterval(60)), "the outbox keeps it, and the row says it's on its way")
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .sending)
        model.mac.state = .live
        model.transcripts.deliver("ra", in: "a", .delivered)
        model.settleHolds(now: t0.addingTimeInterval(61))
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .allowed)
        model.settleHolds(now: t0.addingTimeInterval(61.81))
        XCTAssertNil(model.sessions.held["a"])
    }

    func testTheResultShowsOnlyOnceTheMacHasItAndThenForItsBeat() throws {
        let model = model()
        model.transcripts.onRetry = { _ in }
        model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0)
        model.settleHolds(now: t0.addingTimeInterval(1))
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .sending)
        model.transcripts.deliver("ra", in: "a", .delivered)
        model.settleHolds(now: t0.addingTimeInterval(1.2))
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .allowed)
        model.settleHolds(now: t0.addingTimeInterval(1.99))
        XCTAssertNotNil(model.sessions.held["a"], "a beat from when it landed, not from the tap")
        model.settleHolds(now: t0.addingTimeInterval(2.01))
        XCTAssertNil(model.sessions.held["a"])
    }

    func testAFailedSendSaysNotSentAndRetrySendsAgain() throws {
        let model = model()
        var retried: [RequestID] = []
        let transcripts = model.transcripts
        // As the live link does: the answer goes out again and is on its way.
        transcripts.onRetry = {
            retried.append($0.id)
            transcripts.deliver($0.id, in: "a", .sending)
        }
        model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0)
        model.transcripts.deliver("ra", in: "a", .unknown)

        var hold = try XCTUnwrap(model.sessions.held["a"])
        XCTAssertEqual(model.shown(hold), .notSent)
        XCTAssertTrue(model.canRetry(hold))
        model.settleHolds(now: t0.addingTimeInterval(4))
        XCTAssertNotNil(model.sessions.held["a"], "Not Sent stays to be acted on")

        model.retryHeld("a", now: t0.addingTimeInterval(5))
        XCTAssertEqual(retried, ["ra"])
        hold = try XCTUnwrap(model.sessions.held["a"])
        XCTAssertEqual(hold.since, t0.addingTimeInterval(5), "the beat starts again")
        XCTAssertEqual(model.shown(hold), .sending, "sent again, on its way")
        model.transcripts.deliver("ra", in: "a", .delivered)
        model.settleHolds(now: t0.addingTimeInterval(5.1))
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .allowed)
        model.settleHolds(now: t0.addingTimeInterval(5.91))
        XCTAssertNil(model.sessions.held["a"])
    }

    func testARefusedSendRetriesOnlyWhileTheMacStillAsks() throws {
        let model = model()
        var sent = 0
        model.transcripts.onRetry = { _ in }
        model.requests.onAnswer = { _, _, _, _ in sent += 1 }
        model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0)
        model.transcripts.deliver("ra", in: "a", .failed("Refused."))
        let hold = try XCTUnwrap(model.sessions.held["a"])
        XCTAssertEqual(model.shown(hold), .notSent)
        XCTAssertFalse(model.canRetry(hold), "gone from the Mac's list: nothing to send it to")

        model.requests.replace(["ra": request("ra", in: "a"), "rb": request("rb", in: "b")])
        XCTAssertTrue(model.canRetry(hold), "the Mac asks again")
        model.retryHeld("a", now: t0.addingTimeInterval(2))
        XCTAssertEqual(sent, 2)
        XCTAssertNil(model.requests.request("ra"))
    }

    func testNotSentGivesWayAtItsCap() {
        let model = model()
        model.transcripts.onRetry = { _ in }
        model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0)
        model.transcripts.deliver("ra", in: "a", .failed("Refused."))
        model.settleHolds(now: t0.addingTimeInterval(7.9))
        XCTAssertNotNil(model.sessions.held["a"])
        model.settleHolds(now: t0.addingTimeInterval(8.1))
        XCTAssertNil(model.sessions.held["a"])
    }

    func testANewRequestInTheSameSessionConfirmsTheAnswerAndEndsTheHoldAtItsBeat() throws {
        let model = model()
        model.transcripts.onRetry = { _ in }
        model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0)
        model.sessions.replace([session("a", at: 400, request: "ra2"), session("b", at: 200, request: "rb")], finished: [:])
        model.settleHolds(now: t0.addingTimeInterval(0.1))
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .allowed, "the Mac moved past it, so it has it")
        model.settleHolds(now: t0.addingTimeInterval(0.91))
        XCTAssertNil(model.sessions.held["a"], "the row shows what it asks now")
    }

    func testRowsThatMovedIgnoreATapUntilTheyHaveSettled() throws {
        let model = model()
        model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0)
        model.settleHolds(now: t0.addingTimeInterval(0.81))
        let moved = try XCTUnwrap(model.sessions.movedAt)

        XCTAssertFalse(model.answerFromRow(request("rb", in: "b"), .allow(confirmDestructive: false), now: moved.addingTimeInterval(0.3)),
                       "b slid up under a thumb still on the glass")
        XCTAssertNotNil(model.requests.request("rb"), "nothing sent")
        XCTAssertNil(model.sessions.held["b"])
        XCTAssertTrue(model.answerFromRow(request("rb", in: "b"), .allow(confirmDestructive: false), now: moved.addingTimeInterval(AnswerHold.settle + 0.01)))
        XCTAssertNil(model.requests.request("rb"))
    }

    func testARowArrivingCountsAsAMove() throws {
        let model = model()
        let before = try XCTUnwrap(model.sessions.movedAt)
        model.sessions.replace([session("n", at: 500, request: "rn"), session("a", at: 300, request: "ra"), session("b", at: 200, request: "rb")],
                               finished: [:])
        let moved = try XCTUnwrap(model.sessions.movedAt)
        XCTAssertGreaterThanOrEqual(moved, before)
        XCTAssertFalse(model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: moved.addingTimeInterval(0.1)))
        XCTAssertNotNil(model.requests.request("ra"))
    }

    func testAnotherListsMoveCountsToo() {
        let model = model()
        let elsewhere = t0
        XCTAssertFalse(model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), movedAt: elsewhere,
                                           now: elsewhere.addingTimeInterval(0.8)), "a slow second tap still misses")
        XCTAssertTrue(model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), movedAt: elsewhere,
                                          now: elsewhere.addingTimeInterval(AnswerHold.settle + 0.01)))
    }

    func testAGoneSessionLetsGoAtOnce() {
        let model = model()
        model.answerFromRow(request("ra", in: "a"), .allow(confirmDestructive: false), now: t0)
        model.sessions.replace([session("b", at: 200, request: "rb")], finished: [:])
        model.settleHolds(now: t0.addingTimeInterval(0.1))
        XCTAssertNil(model.sessions.held["a"])
    }
}

@MainActor
extension AnswerHoldTests {
    private func answered(_ outcome: RequestOutcome, then delivery: TranscriptStore.Delivery? = nil, macLine: String? = nil) -> TranscriptStore.AnsweredRequest {
        let request = DemoData(now: .now).requests[0]
        let store = TranscriptStore([:])
        store.onRetry = { _ in }
        store.record(outcome, for: request, in: "s")
        if let delivery { store.deliver(request.id, in: "s", delivery, macLine: macLine) }
        return store.answered["s"]?.first ?? TranscriptStore.AnsweredRequest(request: request, outcome: outcome)
    }

    func testADeniedAnswerTheMacAllowedReadsAsTheMacSaysNotDenied() {
        let row = answered(.denied, then: .answeredElsewhere, macLine: "Allowed on Mac")
        XCTAssertTrue(row.line.hasPrefix("Allowed on Mac"), row.line)
        XCTAssertFalse(row.line.contains("Denied"))
    }

    func testAnAnswerThatDidntWinNeverClaimsTheOutcomeTheUserChose() {
        XCTAssertTrue(answered(.denied, then: .answeredElsewhere).line.hasPrefix("Answered elsewhere"))
        XCTAssertTrue(answered(.denied, then: .gone).line.hasPrefix("Answered elsewhere"))
        XCTAssertTrue(answered(.denied, then: .failed("offline")).line.hasPrefix("Not sent"))
        XCTAssertTrue(answered(.denied, then: .delivered).line.hasPrefix("Denied"))
        XCTAssertTrue(answered(.denied, then: .unknown).line.hasPrefix("Denied"))
    }

    func testARequestThisDevicesOwnAnswerResolvedIsDeliveredNotAnsweredElsewhere() {
        let own = RequestResolution(requestID: "r", by: .device, deviceID: "phone", deviceName: "iPhone", answer: .allow, at: 1)
        let other = RequestResolution(requestID: "r", by: .device, deviceID: "ipad", deviceName: "iPad", answer: .allow, at: 1)
        let mac = RequestResolution(requestID: "r", by: .mac, answer: .allow, at: 1)
        XCTAssertEqual(TranscriptStore.Delivery.afterDoubt(own, thisDevice: "phone"), .delivered)
        XCTAssertEqual(TranscriptStore.Delivery.afterDoubt(other, thisDevice: "phone"), .answeredElsewhere)
        XCTAssertEqual(TranscriptStore.Delivery.afterDoubt(mac, thisDevice: "phone"), .answeredElsewhere)
        XCTAssertEqual(TranscriptStore.Delivery.afterDoubt(nil, thisDevice: "phone"), .answeredElsewhere)
    }
}

@MainActor
extension AnswerHoldTests {
    func testOnlyAnAnswerTheMacTakesSettlesTheActivity() {
        XCTAssertTrue(NotificationAnswer.Result.sent.settles)
        XCTAssertTrue(NotificationAnswer.Result.answeredElsewhere.settles)
        XCTAssertTrue(NotificationAnswer.Result.queued(mac: "MacBook Pro").settles)
        XCTAssertFalse(NotificationAnswer.Result.failed("Unlock your iPhone to allow this.").settles)
        XCTAssertFalse(NotificationAnswer.Result.noMac.settles)
    }

    private func note(_ id: String, _ category: String, t: String? = "request", mac: String? = "m1", at seconds: Double = 10) -> DeliveredRequests.Delivered {
        let payload = t.map { PushPayload(t: $0, mac: mac ?? "", sent: 0, rid: id) }
        return .init(id: id, category: category, payload: mac == nil ? nil : payload, date: Date(timeIntervalSince1970: seconds))
    }

    func testRequestNotificationsTheMacNoLongerHasOpenAreCleared() {
        let asked = Date(timeIntervalSince1970: 100)
        let delivered = [
            note("open", "REQUEST"),
            note("gone", "REQUEST_SAFE"),
            note("question", "QUESTION", t: "question"),
            note("plan", "PLAN", t: "plan"),
            note("new", "REQUEST", at: 200),
            note("other", "REQUEST", mac: "m2"),
            note("done", "FINISHED", t: "finished"),
            note("answered", "ANSWERED", t: nil),
            note("blind", "OPEN", mac: nil),
        ]
        XCTAssertEqual(DeliveredRequests.stale(delivered, mac: "m1", open: ["open"], asked: asked, onlyMac: true),
                       ["gone", "question", "plan", "blind"])
        XCTAssertEqual(DeliveredRequests.stale(delivered, mac: "m1", open: ["open"], asked: asked, onlyMac: false),
                       ["gone", "question", "plan"])
    }

    func testTheApprovalSheetNeverSwapsInAnotherRequest() {
        let requests = (1...3).map { n in
            RemoteRequest(id: "r\(n)", agent: .claude, tool: "Bash", action: .command("echo \(n)"), risk: .normal, answers: [.allow, .deny],
                          title: "side-a", arrivedAt: Double(n))
        }
        XCTAssertNil(ApprovalSheet.shown(requests[0].id, in: Array(requests.dropFirst())))
        XCTAssertEqual(ApprovalSheet.shown(requests[1].id, in: requests)?.id, requests[1].id)
        XCTAssertEqual(ApprovalSheet.next(after: requests[0].id, in: requests), requests[1].id)
        XCTAssertEqual(ApprovalSheet.next(after: requests[2].id, in: requests), requests[1].id)
        XCTAssertNil(ApprovalSheet.next(after: requests[0].id, in: [requests[0]]))
    }
}
