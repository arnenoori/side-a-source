import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

extension XCTestCase {
    @MainActor
    func proofOutbox() throws -> Outbox {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("proof-\(UUID().uuidString)")
        let outbox = try Outbox(file: folder.appendingPathComponent("outbox.sqlite"))
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return outbox
    }
}

@MainActor
final class ReplyFlightsTranscriptProofTests: XCTestCase {
    private struct Silent: Transport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("Unstarted test engine") }
    }

    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let biometric = APIError(code: .confirmRequired, message: "Confirm", details: ["level": "biometric"])
    private let macID = "proof-replies"

    private func link(_ outbox: Outbox) throws -> LiveLink {
        let endpoint = Endpoint(macID: macID, baseURL: try XCTUnwrap(URL(string: "https://fixture.invalid:47800")), serverKeyHash: "k", name: "alex")
        let link = LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "you", deviceName: "iPhone"), outbox: outbox, transport: Silent())
        addTeardownBlock { @MainActor in link.stop() }
        return link
    }

    private func ids(_ store: TranscriptStore) -> [String] {
        let messages = store.messages["s"] ?? []
        let items = TranscriptLayout.items(messages: messages, earlier: 0, outgoing: store.outgoing["s"] ?? [])
        return TranscriptLayout.rows(items, echoes: store.echoes(in: "s")).map(\.id)
    }

    private enum EchoEvent: CaseIterable { case row, carriedRead, send, read, grow }

    private func permutations(_ events: [EchoEvent]) -> [[EchoEvent]] {
        guard !events.isEmpty else { return [[]] }
        return events.flatMap { event in permutations(events.filter { $0 != event }).map { [event] + $0 } }
    }

    func testEchoPermutationsKeepOneStableRow() {
        let orders = permutations(EchoEvent.allCases)
        for named in [false, true] {
            for carried in [false, true] {
                for resigned in [false, true] {
                    for order in orders {
                        checkEcho(order, named: named, carried: carried, resigned: resigned)
                    }
                }
            }
        }
    }

    private func checkEcho(_ order: [EchoEvent], named: Bool, carried: Bool, resigned: Bool) {
        let store = TranscriptStore([:])
        store.now = { [now] in now }
        let earlier = store.send("Read the logs", to: "s", at: now.addingTimeInterval(-20))
        store.bind(earlier.id, item: "earlier", in: "s")
        store.mark(earlier.id, in: "s", carried ? .held : .queued)
        let words = "Rebuild the project after checking its settings"
        let turn = store.send(words, to: "s", at: now.addingTimeInterval(-10))
        if carried { store.carry(in: "s", with: turn.id) }
        let flight = ReplyFlight(session: "s", turn: turn.id, body: RemoteReply(text: words), at: now.timeIntervalSince1970,
                                 phase: .queued(resigned: resigned), key: resigned ? "original" : nil)
        let key = flight.key ?? "item"
        store.bind(turn.id, item: key, in: "s")
        let echo = TranscriptMessage(seq: 41, uuid: "echo", role: .user, at: now.timeIntervalSince1970,
                                     text: carried ? "Read the logs\n" + words : words, replyID: named ? key : nil)
        let previous = TranscriptMessage(seq: 40, uuid: "previous", role: .assistant, at: now.timeIntervalSince1970 - 25, text: "Ready")
        let oldest = TranscriptMessage(seq: 39, uuid: "oldest", role: .assistant, at: now.timeIntervalSince1970 - 30, text: "Ready")
        var arrived = false
        var grown = false
        var acknowledged = false
        for event in order {
            switch event {
            case .row: arrived = true
            case .grow: grown = true
            case .carriedRead: if carried { store.mark(earlier.id, in: "s", .read) }
            case .send, .read:
                acknowledged = true
                store.mark(turn.id, in: "s", event == .send ? .sent : .read)
            }
            store.set((grown ? [oldest, previous] : [previous]) + (arrived ? [echo] : []), hasEarlier: true, for: "s")
            let rows = ids(store)
            let context = "\(order) at \(event), named \(named), carried \(carried), re-signed \(resigned)"
            XCTAssertEqual(Set(rows).count, rows.count, context)
            XCTAssertTrue(rows.contains("m-40"), context)
            XCTAssertEqual(rows.filter { $0 == "o-\(turn.id)" }.count, 1, context)
            // Without the reply key or a carry, the words alone do not identify a still-sending bubble.
            let reconciled = arrived && (named || carried || acknowledged)
            XCTAssertEqual(rows.contains("m-41"), arrived && !reconciled, context)
            if reconciled {
                XCTAssertFalse(store.outgoing["s"]?.contains { $0.id == turn.id || (carried && $0.id == earlier.id) } == true, context)
            }
        }
    }

    func testDeliveryCapabilitiesCrossProduct() {
        let abilities: [SessionAbility] = [.replyTerminal, .followUp, .note, .interrupt]
        let statuses: [SessionStatus] = [.working, .starting, .waiting, .idle, .finished, .exited, .unknown, .init(rawValue: "future")]
        let model = proofModel(now: now)
        XCTAssertEqual(model.deliveries("missing"), [])
        for status in statuses {
            for agent: AgentProvider in [.claude, .codex, .custom, .antigravity] {
                for flags in 0..<64 {
                    let offered = Set(abilities.enumerated().compactMap { flags & (1 << $0.offset) == 0 ? nil : $0.element })
                    let hosted = flags & 16 != 0
                    let waiting = flags & 32 != 0
                    let row = RemoteSession(id: "s", agent: agent, title: "alex", project: "app", status: status,
                                            openRequests: waiting ? ["r"] : [], hosted: hosted ? "host" : nil, abilities: offered)
                    model.sessions.replace([row], finished: [:], now: now)
                    let terminal = offered.contains(.replyTerminal)
                    let follow = offered.contains(.followUp)
                    let claude = agent == .claude
                    let available = (status == .working || status == .starting) && !waiting
                    let expected: [Delivery] = Delivery.allCases.filter { delivery in
                        guard available else { return false }
                        switch delivery {
                        case .steer: return terminal || (hosted && !claude && follow)
                        case .nextStep: return !terminal && (hosted ? claude : offered.contains(.note))
                        case .afterTurn: return follow && (terminal || hosted || claude)
                        case .interrupt: return offered.contains(.interrupt) && (hosted || terminal)
                        }
                    }
                    XCTAssertEqual(model.deliveries("s"), expected, "\(status), \(agent), \(flags)")
                }
            }
        }
    }

    func testSeededHeldDeliverySingleFlight() {
        for seed in 0..<256 {
            var rng = SplitMix64(state: UInt64(seed))
            var state = HeldDelivery.idle
            var active = false
            var requestedAgain = false
            for step in 0..<32 {
                let choice = rng.index(3)
                let next = state.next(choice == 0 ? .done : .asked(caughtUp: choice == 2))
                let starts = !active && choice == 2
                XCTAssertEqual(next.effects.contains(.deliver), starts, "seed \(seed), step \(step)")
                XCTAssertEqual(next.effects.contains(.askAgain), choice == 0 && requestedAgain)
                XCTAssertEqual(next.effects.contains(.restartTimer), !active && choice == 1)
                requestedAgain = choice != 0 && active
                active = choice != 0 && (active || starts)
                XCTAssertEqual(next.state == .delivering || next.state == .deliveringAgain, active)
                state = next.state
            }
        }
    }

    func testSeededSQLiteFIFORecoveryAndForgetAreScoped() async throws {
        for seed in 0..<8 { try await checkSQLiteDrain(seed: UInt64(seed)) }
    }

    private func checkSQLiteDrain(seed: UInt64) async throws {
        let outbox = try proofOutbox()
        let link = try link(outbox)
        let session = RemoteSession(id: "s", agent: .claude, title: "alex", project: "app", status: .idle, statusAt: 1)
        let model = proofModel([session], now: now)
        let flights = link.flights
        flights.model = model
        let mark = try XCTUnwrap(ReplyMark.marks(session, nil).first)
        let time = Date.now.timeIntervalSince1970
        let ids = (0..<8).map { "item-\($0)" }
        let other = Outbox.Item(id: "other", macID: "alex", path: "/test", createdAt: time, expiresAt: time + 100)
        try await outbox.enqueue(other)
        var rng = SplitMix64(state: seed)
        var order = Array(ids.indices)
        for index in order.indices.reversed() { order.swapAt(index, rng.index(index + 1)) }
        var expected: [String: ReplyFlight] = [:]
        for index in order {
            let item = ids[index]
            let body = RemoteReply(text: "Message \(index)")
            let flight = ReplyFlight(session: "s", turn: "turn-\(index)", body: body, at: time + Double(index), phase: .waiting, since: mark)
            expected[item] = flight
            flights.setFlight(flight, item: item)
            await flights.flightWrites?.value
            let saved = await outbox.flights(for: macID)
            XCTAssertEqual(saved, expected, "seed \(seed), item \(index)")
            XCTAssertEqual(flights.flights, expected)
        }
        let recovery = try self.link(outbox)
        recovery.flights.model = model
        await recovery.flights.restoreFlights()
        XCTAssertEqual(recovery.flights.flights, flights.flights)
        var state = RemoteState()
        state.connection = .live(since: time)
        state.epoch = "e"
        state.sessions["s"] = session
        link.apply(state)
        flights.deliverWaiting()
        let waiting = await outbox.items(for: macID)
        XCTAssertTrue(waiting.isEmpty)
        state.caughtUp = true
        link.apply(state)
        for _ in 0..<8 { flights.deliverWaiting() }
        try await proofEventually("held drain completes") { flights.heldDelivery == .idle }
        let posted = await outbox.items(for: macID)
        XCTAssertEqual(posted.map(\.id), ids)
        XCTAssertEqual(model.transcripts.outgoing["s"]?.map(\.id), (0..<8).map { "turn-\($0)" })
        flights.forgetFlights()
        await flights.flightWrites?.value
        XCTAssertTrue(flights.flights.isEmpty)
        let erased = await outbox.flights(for: macID)
        let queue = await outbox.items(for: macID)
        let unaffected = await outbox.items(for: "alex")
        XCTAssertTrue(erased.isEmpty)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(unaffected, [other])
    }

    func testSigningCeilingAndSingleResign() async throws {
        let outbox = try proofOutbox()
        let link = try link(outbox)
        let model = proofModel(now: now)
        let flights = link.flights
        flights.model = model
        let body = RemoteReply(text: "Read the logs", attachments: ["photo"])
        var state = RemoteState()
        state.connection = .live(since: 1)
        state.hello = Hello(app: "1", build: 1, mac: MacInfo(id: macID, name: "alex"), capabilities: [.confirmActions], epoch: "e", serverTime: 0,
                            endpoints: Endpoints(tailnet: "fixture"), keyID: "k")
        link.apply(state)
        let outcome = OutboxOutcome.failed(biometric)
        for ceiling: ConfirmLevel? in [.unlock, nil] {
            let turn = model.transcripts.send(body.text, to: "s", at: now)
            var flight = ReplyFlight(session: "s", turn: turn.id, body: body, at: now.timeIntervalSince1970,
                                     phase: .queued(resigned: false), ceiling: ceiling)
            XCTAssertEqual(flight.next(after: outcome), .resign(.biometric))
            XCTAssertTrue(flight.move(.resign))
            XCTAssertTrue(flight.move(.signed))
            XCTAssertEqual(flight.next(after: outcome), .unsent(reason: biometric.message))
            flights.setFlight(flight, item: "resigned")
            state.outcomes["resigned"] = outcome
            flights.trackSteering(state)
            XCTAssertEqual(flights.flights["resigned"]?.phase, .unsent(reason: biometric.message))
            XCTAssertEqual(flights.flights["resigned"]?.body.attachments, ["photo"])
            flights.forgetFlights()
            await flights.flightWrites?.value
        }
        let signature = await flights.signature(body, session: "s", level: .biometric, ceiling: .unlock)
        guard case .needsFaceID = signature else { return XCTFail("A ceiling must prevent a biometric request") }
        let turn = model.transcripts.send("!echo alex", to: "s", at: now)
        flights.reply(turn.text, turn: turn.id, to: "s", mode: .auto, photos: .taken(["photo"]), key: "untapped", ceiling: .unlock)
        try await proofEventually("the untapped reply is settled") { flights.flights["untapped"]?.isUnsent == true }
        let posted = await outbox.items(for: macID)
        XCTAssertTrue(posted.isEmpty)
        XCTAssertEqual(flights.flights["untapped"]?.body.attachments, ["photo"])
        XCTAssertEqual(model.transcripts.unsent["s"]?.refusal?.code, .confirmRequired)
        await flights.flightWrites?.value
    }

    func testDroppedRepliesReplayOnlyOnceAndOnlyToTheirDevice() {
        for seed in 0..<128 {
            var rng = SplitMix64(state: UInt64(seed))
            let store = TranscriptStore([:])
            let own = rng.index(2) == 0
            let reason: DroppedReply.Reason = rng.index(2) == 0 ? .oldQueue : .sessionEnded
            let turn = store.send("Read the logs", to: "s", at: now)
            store.mark(turn.id, in: "s", .queued)
            let drop = DroppedReply(id: "r", sessionID: "s", text: turn.text, at: now.timeIntervalSince1970 + 1,
                                    device: own ? "you" : "alex", reason: reason)
            var seen: Set<String> = []
            for step in 0..<8 {
                seen = store.settle([drop], device: "you", settled: seen)
                XCTAssertEqual(seen, ["r"])
                let givesBack = reason == .oldQueue || own
                XCTAssertEqual(store.drafts["s"], givesBack ? turn.text : nil, "seed \(seed), step \(step)")
                XCTAssertEqual(store.outgoing["s"]?.map(\.id), givesBack ? [] : [turn.id])
            }
        }
    }

    func testExpiredSignatureResendsOnceUnderOriginalKey() async throws {
        let outbox = try proofOutbox()
        let link = try link(outbox)
        let model = proofModel(now: now)
        let flights = link.flights
        flights.model = model
        guard DeviceKeys.create(for: macID) != nil else { throw XCTSkip("Simulator could not create test device keys") }
        DeviceKeys.promote(for: macID)
        defer { DeviceKeys.delete(for: macID) }
        let expired = APIError(code: .confirmInvalid, message: "Expired", details: ["level": "unlock"])
        let turn = model.transcripts.send("Read the logs", to: "s", at: now)
        let body = RemoteReply(text: turn.text, attachments: ["photo"])
        flights.setFlight(ReplyFlight(session: "s", turn: turn.id, body: body, at: now.timeIntervalSince1970,
                                     phase: .queued(resigned: false), key: "original"), item: "initial")
        var state = RemoteState()
        state.outcomes["initial"] = .failed(expired)
        flights.trackSteering(state)
        flights.trackSteering(state)
        try await proofEventually("one signed retry reaches SQLite") { await outbox.items(for: self.macID).count == 1 }
        let queued = await outbox.items(for: macID)
        let retry = try XCTUnwrap(queued.first)
        XCTAssertNotNil(retry.confirm)
        XCTAssertEqual(retry.idempotencyKey, "original")
        XCTAssertEqual(try JSONDecoder().decode(RemoteReply.self, from: retry.body), body)
        XCTAssertEqual(flights.flights[retry.id]?.phase, .queued(resigned: true))
        state.outcomes[retry.id] = .failed(expired)
        flights.trackSteering(state)
        XCTAssertEqual(model.transcripts.unsent["s"]?.reason, expired.message)
        let final = await outbox.items(for: macID)
        XCTAssertEqual(final, [retry])
        await flights.flightWrites?.value
    }

    private final class WantsFaceID: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String?] = []
        var confirms: [String?] { lock.withLock { seen } }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let count = lock.withLock {
                seen.append(request.value(forHTTPHeaderField: ConfirmSignature.header))
                return seen.count
            }
            let refusal = ErrorBody(error: APIError(code: .confirmRequired, message: "Confirm with Face ID on your iPhone.", details: ["level": "biometric"]))
            let body = try count == 1 ? JSONEncoder().encode(refusal) : JSONEncoder().encode(SettingsResult(settings: SessionSettings(model: "claude-sonnet-5-5")))
            let url = try XCTUnwrap(request.url)
            return (body, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: count == 1 ? 403 : 200, httpVersion: nil, headerFields: nil)))
        }

        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private func tools(_ transport: some Transport, sign: @escaping (DeviceKeys.Signer) -> String?) throws -> MacTools {
        let outbox = try proofOutbox()
        let endpoint = Endpoint(macID: "settings-proof", baseURL: try XCTUnwrap(URL(string: "https://fixture.invalid")), serverKeyHash: "k", name: "alex")
        let engine = SyncEngine(endpoint: endpoint, credentials: KeychainCredentials(), outbox: outbox, transport: transport)
        return MacTools(.live(.init(engine: engine, paired: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox) {
            signer, _, _, _ in sign(signer)
        }))
    }

    func testASettingsChangeTheMacWantsFaceIDForGoesAgainAfterFaceID() async throws {
        let transport = WantsFaceID()
        var asked: [DeviceKeys.Signer] = []
        let tools = try tools(transport) { signer in
            asked.append(signer)
            return signer == .confirm ? "c" : "u"
        }
        let row = RemoteSession(id: "s", agent: .claude, title: "s", project: "p", status: .idle)
        let result = try await tools.change(row, SettingsChange(model: "claude-sonnet-5-5"), title: "Sonnet 5.5")
        XCTAssertEqual(asked, [.unlock, .confirm])
        XCTAssertEqual(transport.confirms, ["u", "c"])
        XCTAssertEqual(result.settings.model, "claude-sonnet-5-5")
        XCTAssertEqual(tools.settings(of: row).model, "claude-sonnet-5-5")
    }

    func testACancelledFaceIDForASettingsChangeSendsNothingMore() async throws {
        let transport = WantsFaceID()
        let tools = try tools(transport) { $0 == .confirm ? nil : "u" }
        let row = RemoteSession(id: "s", agent: .claude, title: "s", project: "p", status: .idle)
        do {
            _ = try await tools.change(row, SettingsChange(model: "claude-sonnet-5-5"), title: "Sonnet 5.5")
            XCTFail("changed without Face ID")
        } catch ToolError.cancelled {}
        XCTAssertEqual(transport.confirms, ["u"])
        XCTAssertNil(tools.changed["s"])

        let locked = try self.tools(WantsFaceID()) { _ in nil }
        do {
            _ = try await locked.change(row, SettingsChange(model: "claude-sonnet-5-5"), title: "Sonnet 5.5")
            XCTFail("changed unsigned")
        } catch ToolError.locked {}
    }

    func testTheStartRequestNamesThePhotosAndTheSignatureCoversThem() throws {
        let plain = StartHosted(cwd: "/tmp/app", agent: .claude, prompt: "Look at this")
        let with = StartHosted(cwd: "/tmp/app", agent: .claude, prompt: "Look at this", attachments: ["0123456789ab", "ba9876543210"])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(with)) as? [String: Any])
        XCTAssertEqual(json["attachments"] as? [String], ["0123456789ab", "ba9876543210"])
        XCTAssertEqual(json["prompt"] as? String, "Look at this")
        XCTAssertNotEqual(try ConfirmMessage.subject(start: plain), try ConfirmMessage.subject(start: with))
        let bare = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        XCTAssertEqual(bare["attachments"] as? [String], [])
    }

    func testCancelHeldWithdrawsWaitingFlightAndRestoresDraft() async throws {
        let outbox = try proofOutbox()
        let link = try link(outbox)
        let model = proofModel(now: now)
        let flights = link.flights
        flights.model = model
        let turn = model.transcripts.send("Fix while offline", to: "s", at: now)
        flights.hold(RemoteReply(text: turn.text, attachments: ["p1"]), turn: turn.id, session: "s", needs: nil, key: "held-1")
        XCTAssertTrue(flights.hasHeld(turn: turn.id))
        XCTAssertTrue(flights.cancelHeld(turn: turn.id))
        model.transcripts.withdraw(turn.id, in: "s", restoring: true)
        XCTAssertFalse(flights.hasHeld(turn: turn.id))
        XCTAssertNil(flights.flights["held-1"])
        XCTAssertEqual(model.transcripts.drafts["s"], "Fix while offline")
        XCTAssertEqual(model.transcripts.outgoing["s"]?.isEmpty ?? true, true)
        // Already-queued or unanswered-reheld flights cannot be locally cancelled (they may have reached the Mac).
        let sentTurn = model.transcripts.send("Already sent", to: "s", at: now)
        flights.setFlight(ReplyFlight(session: "s", turn: sentTurn.id, body: RemoteReply(text: sentTurn.text),
                                      at: now.timeIntervalSince1970, phase: .queued(resigned: false)), item: "queued-1")
        XCTAssertFalse(flights.hasHeld(turn: sentTurn.id))
        XCTAssertFalse(flights.cancelHeld(turn: sentTurn.id))

        let unansweredTurn = model.transcripts.send("Unanswered", to: "s", at: now)
        flights.setFlight(ReplyFlight(session: "s", turn: unansweredTurn.id, body: RemoteReply(text: unansweredTurn.text),
                                      at: now.timeIntervalSince1970, phase: .waiting, queuedAt: now.timeIntervalSince1970, key: "orig-key"),
                          item: "unanswered-1")
        XCTAssertFalse(flights.hasHeld(turn: unansweredTurn.id))
        XCTAssertFalse(flights.cancelHeld(turn: unansweredTurn.id))
        XCTAssertFalse(model.transcripts.heldTurns.contains(unansweredTurn.id))
        await flights.flightWrites?.value
    }
}
