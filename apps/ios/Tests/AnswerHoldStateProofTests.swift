import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

@MainActor
func proofModel(_ sessions: [RemoteSession] = [], requests: [RemoteRequest] = [], now: Date) -> AppModel {
    let model = AppModel(mac: MacConnection(name: "alex", state: .live, lastSeen: now), sessions: SessionsStore(sessions),
                         requests: RequestsStore(requests), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                         history: HistoryStore([]), isDemo: false, paired: true)
    model.transcripts.now = { now }
    model.requests.onResolve = { [weak model] request, outcome in
        guard let session = request.sessionID else { return }
        model?.sessions.resolve(request.id, in: session)
        model?.transcripts.record(outcome, for: request, in: session)
    }
    return model
}

@MainActor
final class AnswerHoldStateProofTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)
    private let missing = APIError(code: .requestNotFound, message: "Gone")
    private let refused = APIError(code: .confirmRequired, message: "Confirm")

    func testAnswerAttemptCrossProduct() {
        let attempts: [AnswerAttempt] = [.sending(item: "i", retried: false), .sending(item: "i", retried: true),
                                         .retrying(item: "i"), .unknown(item: "i")]
        let outcomes: [OutboxOutcome?] = [nil, .delivered(Data()), .answeredElsewhere(nil), .unknown, .notDelivered, .failed(missing), .failed(refused)]
        let expected: [[TranscriptStore.Delivery]] = [
            [.sending, .delivered, .answeredElsewhere, .unknown, .unknown, .failed("Gone"), .failed("Confirm")],
            [.sending, .delivered, .delivered, .unknown, .unknown, .gone, .failed("Confirm")],
        ]
        for (index, attempt) in attempts.enumerated() {
            for (column, outcome) in outcomes.enumerated() {
                for resolved in [false, true] {
                    var state = RemoteState()
                    state.outcomes["i"] = outcome
                    state.outcomes["unrelated"] = .delivered(Data())
                    if resolved { state.resolved["r"] = .init(requestID: "r", by: .mac, at: 1) }
                    let delivery: TranscriptStore.Delivery? = switch index {
                    case 0, 1: expected[index][column]
                    case 2: .sending
                    default: resolved ? nil : .unknown
                    }
                    let next: AnswerAttempt? = switch delivery {
                    case .sending: attempt
                    case .unknown: .unknown(item: "i")
                    default: nil
                    }
                    let actual = attempt.advanced(in: state, request: "r")
                    XCTAssertEqual(actual.delivery, delivery, "\(attempt), \(column), \(resolved)")
                    XCTAssertEqual(actual.next, next)
                }
            }
        }
        for device in [nil, "alex", "you"] {
            let resolution = device.map { RequestResolution(requestID: "r", by: .device, deviceID: $0, at: 1) }
            XCTAssertEqual(TranscriptStore.Delivery.afterDoubt(resolution, thisDevice: "you"), device == "you" ? .delivered : .answeredElsewhere)
        }
    }

    private func request(_ id: String) -> RemoteRequest {
        RemoteRequest(id: id, sessionID: id, agent: .claude, tool: "Bash", action: .command("swift test"),
                      risk: .normal, answers: [.allow, .deny], title: "alex", arrivedAt: 1)
    }

    private func model() -> AppModel {
        let requests = [request("a"), request("b")]
        let sessions = requests.map { RemoteSession(id: $0.id, agent: .claude, title: "alex", project: "app",
                                                    status: .waiting, openRequests: [$0.id]) }
        let model = proofModel(sessions, requests: requests, now: start)
        model.transcripts.onRetry = { [weak model] row in model?.transcripts.deliver(row.id, in: row.id, .sending) }
        return model
    }

    func testTapGuardDoesNotSendOrChangeWaitingCount() {
        XCTAssertEqual(AnswerHold.settle, 1.05, accuracy: 0.000_001)
        for offset in [-1.0, 0, 0.8, 1.049, 1.051, 2] {
            for allow in [false, true] {
                let model = model()
                let moved = max(start, model.sessions.movedAt ?? start)
                let now = moved.addingTimeInterval(offset)
                let answer: RemoteAnswer = allow ? .allow(confirmDestructive: false) : .deny(message: nil)
                var sent = 0
                model.requests.onAnswer = { _, _, _, _ in sent += 1 }
                let accepts = offset > 1.05
                XCTAssertEqual(model.answerFromRow(request("a"), answer, movedAt: moved, now: now), accepts)
                XCTAssertEqual(sent, accepts ? 1 : 0)
                XCTAssertEqual(model.waitingCount, 2)
                if accepts {
                    XCTAssertFalse(model.answerFromRow(request("a"), answer, now: now))
                    XCTAssertEqual(sent, 1)
                }
            }
        }
    }

    func testSeededAnswerLifecycle() throws {
        let results: [TranscriptStore.Delivery] = [.sending, .delivered, .answeredElsewhere, .unknown, .failed("Confirm")]
        for seed in 0..<160 {
            var random = SplitMix64(state: UInt64(seed))
            let model = model()
            let tap = max(start, model.sessions.movedAt ?? start).addingTimeInterval(2)
            let allow = random.index(2) == 0
            XCTAssertTrue(model.answerFromRow(request("a"), allow ? .allow(confirmDestructive: false) : .deny(message: nil), now: tap))
            for step in 0..<16 {
                let context = "seed \(seed), step \(step)"
                let now = tap.addingTimeInterval(Double(step) * 2)
                model.mac.state = random.index(2) == 0 ? .live : .offline(.macAsleep)
                if let hold = model.sessions.held["a"], hold.confirmedAt == nil {
                    let result = results[random.index(results.count)]
                    model.transcripts.deliver("a", in: "a", result, macLine: "Answered by alex")
                    let expected: AnswerHold.Shown = switch result {
                    case .delivered: allow ? .allowed : .denied
                    case .answeredElsewhere: .elsewhere("Answered by alex")
                    case .unknown, .failed: .notSent
                    default: .sending
                    }
                    XCTAssertEqual(model.shown(hold), expected, context)
                    XCTAssertEqual(model.canRetry(hold), result == .unknown, context)
                    if result == .unknown, random.index(2) == 0 {
                        model.retryHeld("a", now: now)
                        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .sending, context)
                    }
                }
                let before = model.sessions.held["a"]
                let delivery = before.flatMap { model.answered($0)?.delivery }
                let expectedEnd = before.flatMap { hold -> Date? in
                    if let confirmed = hold.confirmedAt { return confirmed.addingTimeInterval(0.8) }
                    switch delivery {
                    case .delivered?, .answeredElsewhere?: return now.addingTimeInterval(0.8)
                    case .unknown?, .failed?: return hold.since.addingTimeInterval(8)
                    default: return model.mac.shown == .live ? hold.since.addingTimeInterval(15) : nil
                    }
                }
                let stays = before != nil && (expectedEnd.map { $0 > now } ?? true)
                XCTAssertEqual(model.settleHolds(now: now), stays ? expectedEnd ?? now.addingTimeInterval(0.5) : nil, context)
                XCTAssertEqual(model.sessions.held["a"] != nil, stays, context)
                XCTAssertEqual(model.waitingCount, stays ? 2 : 1, context)
            }
        }
    }

    func testOfflineHoldAndRefusedRetryBoundaries() throws {
        let model = model()
        let tap = max(start, model.sessions.movedAt ?? start).addingTimeInterval(2)
        XCTAssertTrue(model.answerFromRow(request("a"), .deny(message: nil), now: tap))
        let late = tap.addingTimeInterval(60)
        model.mac.state = .offline(.macAsleep)
        XCTAssertEqual(model.settleHolds(now: late), late.addingTimeInterval(0.5))
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .sending)
        XCTAssertEqual(model.waitingCount, 2)

        model.transcripts.deliver("a", in: "a", .failed("Confirm"))
        let hold = try XCTUnwrap(model.sessions.held["a"])
        XCTAssertFalse(model.canRetry(hold))
        model.requests.replace(["a": request("a"), "b": request("b")])
        XCTAssertTrue(model.canRetry(hold))
        XCTAssertEqual(model.waitingCount, 2, "a returned request and its hold count once")
        model.mac.state = .live
        model.retryHeld("a", now: late)
        XCTAssertEqual(model.shown(try XCTUnwrap(model.sessions.held["a"])), .sending)
        XCTAssertNotNil(model.settleHolds(now: late.addingTimeInterval(14.999)))
        XCTAssertNil(model.settleHolds(now: late.addingTimeInterval(15)))
        XCTAssertEqual(model.waitingCount, 1)
    }

    func testElsewhereWithoutResolutionDoesNotClaimTheTappedAnswer() throws {
        let model = model()
        let now = max(start, model.sessions.movedAt ?? start).addingTimeInterval(2)
        XCTAssertTrue(model.answerFromRow(request("a"), .allow(confirmDestructive: false), now: now))
        model.transcripts.deliver("a", in: "a", .answeredElsewhere)
        model.settleHolds(now: now)
        let shown = model.shown(try XCTUnwrap(model.sessions.held["a"]))
        XCTAssertEqual(shown, .elsewhere("Answered elsewhere"))
    }
}
