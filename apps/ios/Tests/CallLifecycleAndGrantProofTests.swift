import SideAProtocol
import SideARemoteKit
import UIKit
import XCTest
@testable import SideARemote

@MainActor
func proofEventually(_ description: String, _ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        await Task.yield()
    }
    throw ProofTimeout(description: description)
}

private struct ProofTimeout: Error {
    let description: String
}

@MainActor
final class CallLifecycleAndGrantProofTests: XCTestCase {
    private final class Line: CallTransport, CallHost {
        nonisolated deinit {}

        let audio = AsyncStream<CallTransportEvent>.makeStream()
        let host = AsyncStream<CallUpdate>.makeStream()
        var events: AsyncStream<CallTransportEvent> { audio.stream }
        var updates: AsyncStream<CallUpdate> { host.stream }
        let takesHandsFree = true
        let takesRetry = true
        var started = false
        var ends = 0
        var hangUps = 0
        var sent: [String] = []
        var grantRequested = false
        var beforeAnswer: (() -> Void)?
        var line: CallLine { CallLine(transport: self, host: self) }

        func start(exchange: @escaping @MainActor (String) async throws -> String) async throws {
            _ = try await exchange("offer")
            started = true
        }
        func exchange(_ offer: String) async throws -> String { "answer" }
        func exchange(_ offer: String, handsFree reason: String?) async throws -> CallAnswer {
            grantRequested = reason != nil
            beforeAnswer?()
            return CallAnswer(sdp: "answer", handsFree: grantRequested)
        }
        func setMuted(_ muted: Bool) {}
        func end() async { ends += 1; audio.continuation.finish(); host.continuation.finish() }
        func hangUp() async { hangUps += 1 }
        func sent(_ proposal: CallProposal, turn: String?) { sent.append(proposal.id) }
        func discarded(_ proposal: CallProposal) {}
        func withdrawn(_ proposal: CallProposal) {}
    }

    private let now = Date(timeIntervalSinceReferenceDate: 10)

    func testPhaseCrossProductAndAbsorption() {
        let later = now.addingTimeInterval(1)
        let reasons: [CallEnd] = [.hungUp, .left, .microphone, .dropped, .closed(.revoked), .failed("offline")]
        let phases: [CallPhase] = [.idle, .connecting, .live(since: now)] + reasons.flatMap { [.ending($0), .ended($0)] }
        let inputs: [CallPhase.Input] = [.dial, .connected(now), .connected(later)] + reasons.flatMap { [.end($0), .ended($0)] }
        for phase in phases {
            for input in inputs {
                let expected: CallPhase = switch input {
                case .dial where phase == .idle: .connecting
                case .connected(let date) where phase == .connecting: .live(since: date)
                case .end(let reason) where phase.end == nil: .ending(reason)
                case .ended(let reason) where !phase.isOver: .ended(phase.end ?? reason)
                default: phase
                }
                let next = phase.after(input)
                XCTAssertEqual(next, expected, "\(phase) × \(input)")
                if let end = phase.end { XCTAssertEqual(next.end, end) }
                if next.isOver { for late in inputs { XCTAssertEqual(next.after(late), next) } }
            }
        }
    }

    func testHandoffCrossProduct() {
        typealias State = CallHandoff.State
        let hostStates: [CallProposalState] = [.proposed, .sent, .queued, .read, .failed, .discarded, .stale, .withdrawn, .init(rawValue: "future")]
        let hostTruth: [State] = [.proposed, .sent, .queued, .read, .failed("offline"), .discarded, .failed("offline"), .discarded, .proposed]
        let bubbleStates: [TranscriptStore.Outgoing.State?] = [nil, .sending, .sent, .queued, .note, .held, .read, .unsent, .takingBack, .withdrawn]
        let localTruth: [State] = [.sent, .sending, .sent, .queued, .queued, .queued, .read, .failed("offline"), .takingBack, .takenBack]
        let progress: [State] = [.sending, .sent, .queued, .read]
        let decisions: [CallHandoff.Decision] = [.open, .discarded, .sent(turn: nil), .sent(turn: "t")]
        for (index, host) in hostStates.enumerated() {
            for decision in decisions {
                for (column, bubble) in bubbleStates.enumerated() {
                    for flags in 0..<8 {
                        let shown = flags & 1 != 0
                        let takenBack = flags & 2 != 0
                        let unsent = TranscriptStore.Unsent(text: "alex", reason: "offline", item: nil)
                        let proposal = CallProposal(id: "p", text: "alex", delivery: .now, state: host, reason: "offline")
                        let handoff = CallHandoff(proposal: proposal, decision: decision, takenBack: takenBack)
                        let outgoing = bubble.map { [TranscriptStore.Outgoing(id: "t", text: "alex", at: now, state: $0)] } ?? []
                        let failure = flags & 4 != 0 ? unsent : nil
                        let after: State = host == .withdrawn ? .takenBack : [.queued, .read, .failed].contains(host) ? hostTruth[index] : .sent
                        var expected = localTruth[column]
                        if let own = progress.firstIndex(of: expected), let remote = progress.firstIndex(of: hostTruth[index]), remote > own {
                            expected = progress[remote]
                        }
                        if bubble == .unsent, failure == nil { expected = .failed("") }
                        if bubble == nil {
                            expected = shown ? .read : failure != nil ? .failed("offline") : takenBack && host != .read ? .takenBack : after
                        }
                        switch decision {
                        case .open: expected = hostTruth[index]
                        case .discarded: expected = .discarded
                        case .sent(nil): expected = after
                        case .sent: break
                        }
                        XCTAssertEqual(handoff.state(outgoing: outgoing, shown: shown, unsent: failure), expected, "\(host), \(decision), \(column), \(flags)")
                    }
                }
            }
        }
    }

    private func session(_ mode: PermissionMode?) -> RemoteSession {
        RemoteSession(id: "s", agent: .claude, title: "alex", project: "app", status: .idle, settings: SessionSettings(mode: mode))
    }

    func testSeededGrantAndProposalTraces() async throws {
        for seed in 0..<32 {
            var random = SplitMix64(state: UInt64(seed))
            let model = proofModel([session(.bypassPermissions)], now: now)
            let call = CallModel(sessionID: "s", macID: model.macID, model: model, now: { [now] in now })
            let line = Line()
            let revokedBeforeAnswer = seed.isMultiple(of: 4)
            if revokedBeforeAnswer { line.beforeAnswer = { call.apply(CallUpdate(callID: "c", sessionID: "s", state: .live)) } }
            call.dial { .success(line.line) }
            try await proofEventually("line started") { line.started }
            line.beforeAnswer = nil
            call.apply(.connected)
            XCTAssertTrue(line.grantRequested)
            var grant = !revokedBeforeAnswer
            var sent: Set<String> = []
            var firstSent: CallUpdate?
            for step in 0..<24 {
                let mode: PermissionMode? = random.index(4) == 0 ? nil : .bypassPermissions
                model.sessions.replace([session(mode)], finished: [:], now: now)
                let event = random.index(7)
                if event == 0 { call.confirmEachFromNow() }
                if event < 2 { grant = false }
                let id = "p\(step)"
                let shell = event == 2
                let restart = event == 3
                let proposal = CallProposal(id: id, text: shell ? "!echo alex" : "Read alex", delivery: restart ? .restart : .now,
                                            handsFree: true)
                let update = CallUpdate(callID: "c", sessionID: "s", state: .live, proposal: proposal, handsFree: event != 1)
                let before = line.sent.count
                call.apply(update)
                let permits = grant && mode != nil && !shell && !restart && !sent.contains(id)
                if permits {
                    sent.insert(id)
                    if firstSent == nil { firstSent = update }
                }
                XCTAssertEqual(line.sent.count - before, permits ? 1 : 0, "seed \(seed), step \(step)")
                XCTAssertEqual(call.handsFree, grant)
                XCTAssertEqual(call.sendsFree, grant && mode != nil)
                call.apply(update)
                if event > 3, let firstSent { call.apply(firstSent) }
                XCTAssertEqual(Set(line.sent), sent)
                XCTAssertEqual(line.sent.count, sent.count)
                for turn in model.transcripts.outgoing["s"] ?? [] { model.transcripts.mark(turn.id, in: "s", .sent) }
            }
            call.end(.left)
            call.apply(.ended(.dropped))
            try await proofEventually("line closed") { call.state.isOver && line.hangUps == 1 }
            XCTAssertEqual(call.state, .ended(.left))
            XCTAssertEqual(line.ends, 1)
            XCTAssertFalse(call.handsFree)
        }
    }

    func testLateDialAndCoordinatorCleanup() async throws {
        for background in [false, true] {
            let calls = Calls(watchesForeground: background)
            let model = proofModel([session(nil)], now: now)
            let line = Line()
            var late: CheckedContinuation<Result<CallLine, CallEnd>, Never>?
            calls.connect = { _, _ in { await withCheckedContinuation { late = $0 } } }
            let call = try XCTUnwrap(calls.start("s", on: model))
            try await proofEventually("dial is waiting") { late != nil }
            if background {
                NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            } else {
                calls.macGone("unrelated")
                XCTAssertTrue(calls.showing)
                calls.macGone(model.macID)
            }
            late?.resume(returning: .success(line.line))
            late = nil
            try await proofEventually("late line closed") { call.state.isOver && line.hangUps == 1 }
            XCTAssertEqual(call.state, .ended(background ? .left : .hungUp))
            XCTAssertEqual(line.ends, 1)
            XCTAssertFalse(line.started)
            XCTAssertFalse(calls.showing)
            XCTAssertFalse(calls.onCall)
            XCTAssertNil(Microphone.shared.current)
        }
    }

    func testHandsFreeReasonSanitizesSeededTitles() {
        let alphabet = Array("alex you'\u{202E}\u{200B}\u{2028}\u{2029}\n\r\t\"“”‹»\u{07}😺".unicodeScalars)
        for seed in 0..<300 {
            var random = SplitMix64(state: UInt64(seed))
            let length = random.index(160)
            let title = String(String.UnicodeScalarView((0..<length).map { _ in alphabet[random.index(alphabet.count)] }))
            let reason = CallModel.handsFreeReason(title)
            let pieces = reason.components(separatedBy: CharacterSet(charactersIn: "“”"))
            XCTAssertTrue(pieces.count == 1 || pieces.count == 3, "seed \(seed)")
            if pieces.count == 3 {
                let caption = pieces[1]
                XCTAssertLessThanOrEqual(caption.count, 60)
                XCTAssertFalse(caption.contains("  "))
                XCTAssertTrue(caption.unicodeScalars.allSatisfy { "alexyou' 😺…".unicodeScalars.contains($0) })
            }
            XCTAssertTrue(reason.hasSuffix("without confirming each one"))
        }
    }

    private final class KeyBackend: CallSetupBackend {
        nonisolated deinit {}

        var settings = CallSettings(on: false, hasKey: false, voice: "marin", voices: [], pricePerMinute: 0)
        var keys: [String] = []
        var keyError: Error?
        var onKey: (() -> Void)?

        func read() async throws -> CallSettings { settings }
        func change(_ change: CallSettingsChange) async throws -> CallSettings { settings }

        func send(key: String) async throws -> CallSettings {
            keys.append(key)
            onKey?()
            if let keyError { throw keyError }
            settings.hasKey = true
            return settings
        }

        func removeKey() async throws -> CallSettings { settings }
        func sample(_ voice: String, ask: CallSampleAsk) async throws -> Data { Data() }
        func offersChanged() async {}
    }

    private func refusal(_ problem: CallKeyProblem) -> RemoteFailure {
        RemoteFailure(status: 422, error: APIError(code: .callKeyInvalid, message: "No.", details: ["reason": problem.rawValue]))
    }

    func testAKeyTheMacDidntAnswerForInTimeReadsTheSettingsAgain() async {
        let fake = KeyBackend()
        fake.keyError = URLError(.timedOut)
        let store = CallSetupStore(backend: fake)
        let entry = CallKeyEntry()
        entry.text = "sk-test-key"
        let taken = await entry.send(to: store, reachable: true)
        XCTAssertFalse(taken)
        XCTAssertEqual(entry.problem, .noAnswer)
        XCTAssertEqual(store.settings, fake.settings, "read again, not left as it was before the key went")
        XCTAssertEqual(entry.text, "sk-test-key", "still here to send again")
    }

    func testTheKeyLeavesTheFieldWhenTheMacTakesIt() async {
        let fake = KeyBackend()
        let entry = CallKeyEntry()
        entry.paste("  sk-test-key\n")
        XCTAssertEqual(entry.text, "sk-test-key")
        let taken = await entry.send(to: CallSetupStore(backend: fake), reachable: true)
        XCTAssertTrue(taken)
        XCTAssertEqual(fake.keys, ["sk-test-key"])
        XCTAssertEqual(entry.text, "")
        XCTAssertEqual(entry.accepted, 1)
    }

    func testARefusedKeyStaysToBeCorrectedWithItsOwnReason() async {
        let fake = KeyBackend()
        let store = CallSetupStore(backend: fake)
        for problem in CallKeyProblem.allCases {
            fake.keyError = refusal(problem)
            let entry = CallKeyEntry()
            entry.text = "sk-test-key"
            let taken = await entry.send(to: store, reachable: true)
            XCTAssertFalse(taken)
            XCTAssertEqual(entry.problem, .refused(problem))
            XCTAssertEqual(entry.text, "sk-test-key")
            entry.text += "x"
            XCTAssertNil(entry.problem, "editing it clears what was said of the old one")
        }
        let reasons = Set(CallKeyProblem.allCases.map { CallKeyStep.message(.refused($0), mac: "Mac") })
        XCTAssertEqual(reasons.count, 3, "wrong, no credit and not allowed each say their own fix")
        // An older Mac's refusal, with no reason, reads as a wrong key.
        XCTAssertEqual(CallKeyProblem(APIError(code: .callKeyInvalid, message: "No.")), .wrong)
    }

    func testAKeyForAMacOutOfReachWaitsAndGoesWhenItIsBack() async {
        let fake = KeyBackend()
        let store = CallSetupStore(backend: fake)
        let entry = CallKeyEntry()
        entry.text = "sk-test-key"
        let sentOffline = await entry.send(to: store, reachable: false)
        XCTAssertFalse(sentOffline)
        XCTAssertEqual(entry.phase, .waiting)
        XCTAssertTrue(fake.keys.isEmpty)
        XCTAssertEqual(entry.text, "sk-test-key", "no wipe while it waits")
        let sentWhenBack = await entry.macBack(store)
        XCTAssertTrue(sentWhenBack)
        XCTAssertEqual(fake.keys, ["sk-test-key"])

        // The way to the Mac failing mid-send is waiting too.
        fake.keyError = URLError(.networkConnectionLost)
        let second = CallKeyEntry()
        second.text = "sk-test-other"
        _ = await second.send(to: store, reachable: true)
        XCTAssertEqual(second.phase, .waiting)
        XCTAssertNil(second.problem)
    }

    func testTheKeyLeavesTheFieldWhenSetupClosesOrTheAppLeaves() async {
        let fake = KeyBackend()
        let store = CallSetupStore(backend: fake)
        let entry = CallKeyEntry()
        entry.text = "sk-test-key"
        fake.keyError = refusal(.wrong)
        _ = await entry.send(to: store, reachable: true)
        entry.left()
        XCTAssertEqual(entry.text, "")
        XCTAssertNil(entry.problem)

        let waiting = CallKeyEntry()
        waiting.text = "sk-test-key"
        _ = await waiting.send(to: store, reachable: false)
        waiting.left()
        XCTAssertEqual(waiting.text, "")
        XCTAssertEqual(waiting.phase, .editing, "nothing goes by itself once it has left")
        let sentAfterLeaving = await waiting.macBack(store)
        XCTAssertFalse(sentAfterLeaving)

        // Leaving while the Mac checks: the field is empty whatever the answer, and a refusal of a key no longer there
        // isn't shown on coming back.
        let checking = CallKeyEntry()
        checking.text = "sk-test-key"
        fake.keyError = refusal(.credit)
        fake.onKey = { checking.left() }
        _ = await checking.send(to: store, reachable: true)
        XCTAssertEqual(checking.text, "")
        XCTAssertNil(checking.problem)
        XCTAssertEqual(checking.phase, .editing)
    }

    func testFaceIDCancelledSendsNothingAndKeepsTheKey() async {
        let fake = KeyBackend()
        fake.keyError = ToolError.cancelled
        let entry = CallKeyEntry()
        entry.text = "sk-test-key"
        _ = await entry.send(to: CallSetupStore(backend: fake), reachable: true)
        XCTAssertEqual(entry.phase, .editing)
        XCTAssertNil(entry.problem)
        XCTAssertEqual(entry.text, "sk-test-key")
        entry.text = "sk-test key"
        _ = await entry.send(to: CallSetupStore(backend: fake), reachable: true)
        XCTAssertEqual(entry.problem, .notAKey)
    }
}
