import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// The phone's live call host against a scripted Mac in this process: the routes it calls, the `call.update` it hears
/// and reads back, and the reply a proposal becomes. The audio is a fake; nothing reaches OpenAI.
@MainActor
final class CallLiveTests: XCTestCase {
    /// The Mac's call routes, answering as its broker does, and remembering what it was asked.
    private final class ScriptedMac: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URLRequest] = []
        private var _call: CallUpdate
        private var _leaseFails = false
        private var _acks: [CallProposalAck] = []
        let leaseSeconds: Int

        init(leaseSeconds: Int = 30) {
            self.leaseSeconds = leaseSeconds
            _call = CallUpdate(callID: "c1", sessionID: "s", state: .live)
        }

        var requests: [URLRequest] { lock.withLock { seen } }
        var acks: [CallProposalAck] { lock.withLock { _acks } }
        var call: CallUpdate {
            get { lock.withLock { _call } }
            set { lock.withLock { _call = newValue } }
        }
        func leaseFails(_ fails: Bool) { lock.withLock { _leaseFails = fails } }
        func asked(_ method: String, _ path: String) -> [URLRequest] {
            requests.filter { $0.httpMethod == method && $0.url?.path == path }
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { seen.append(request) }
            let (status, body) = try answer(request)
            if status == 0 { throw URLError(.timedOut) }
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badURL)
            }
            return (body, response)
        }

        private func answer(_ request: URLRequest) throws -> (Int, Data) {
            let encoder = JSONEncoder()
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("POST", "/v1/sessions/s/call"):
                // A start that asks for the hands-free grant gets it, as it does from the Mac's broker in a session that
                // runs without asking.
                let granted = try JSONDecoder().decode(CallStart.self, from: request.httpBody ?? Data()).handsFree == true
                if granted { call.handsFree = true }
                return (201, try encoder.encode(CallStarted(callID: "c1", sdp: "v=0 answer", leaseSeconds: leaseSeconds, handsFree: granted ? true : nil)))
            case ("DELETE", "/v1/sessions/s/call/c1/hands-free"):
                var updated = call
                updated.handsFree = nil
                updated.proposal?.handsFree = nil
                call = updated
                return (200, try encoder.encode(updated))
            case ("GET", "/v1/sessions/s/call"):
                return (200, try encoder.encode(call))
            case ("POST", "/v1/sessions/s/call/c1/lease"):
                if lock.withLock({ _leaseFails }) { return (0, Data()) }
                return (200, try encoder.encode(CallLease(leaseSeconds: leaseSeconds, state: call.state)))
            case ("DELETE", let path) where path.hasPrefix("/v1/sessions/s/queue/"):
                return (204, Data())
            case ("DELETE", "/v1/sessions/s/call/c1"):
                call = CallUpdate(callID: "c1", sessionID: "s", state: .ended, proposal: call.proposal, ended: .hungUp)
                return (204, Data())
            case ("POST", let path) where path.hasPrefix("/v1/sessions/s/call/c1/proposals/"):
                let ack = try JSONDecoder().decode(CallProposalAck.self, from: request.httpBody ?? Data())
                lock.withLock { _acks.append(ack) }
                var updated = call
                // As the Mac's broker takes them: `withdrawn` before it went is a discard, `confirm_required` waits.
                let went = [.sent, .queued].contains(updated.proposal?.state)
                switch ack.outcome {
                case .discarded: updated.proposal?.state = .discarded
                case .withdrawn: updated.proposal?.state = went ? .withdrawn : .discarded
                case .failed where ack.reason == "confirm_required": break
                case .failed: updated.proposal?.state = .failed
                default: updated.proposal?.state = ack.item?.delivery == .queued ? .queued : .sent
                }
                call = updated
                return (200, try encoder.encode(updated))
            default:
                return (404, Data())
            }
        }

        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no events socket: the test plays the link's state") }
    }

    /// Audio that connects as soon as the host answers its offer.
    private final class FakeAudio: CallTransport {
        nonisolated deinit {}

        let events: AsyncStream<CallTransportEvent>
        private let heard: AsyncStream<CallTransportEvent>.Continuation
        private(set) var answer: String?
        private(set) var ended = false

        init() { (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self) }

        func start(exchange: @escaping @MainActor (String) async throws -> String) async throws {
            heard.yield(.connecting)
            answer = try await exchange("v=0 offer")
            heard.yield(.connected)
        }

        func setMuted(_ muted: Bool) {}
        func end() async {
            ended = true
            heard.finish()
        }
    }

    private struct Signed: Equatable {
        let signer: DeviceKeys.Signer
        let purpose: ConfirmPurpose
        let subject: String
    }

    private let endpoint = Endpoint(macID: "callmac", baseURL: URL(string: "https://100.64.0.9:47800")!, serverKeyHash: "k", name: "Studio")
    private var signed: [Signed] = []
    /// The Face ID prompts asked afresh, by their reason, and whether Face ID is given.
    private var askedAfresh: [String] = []
    private var declinesFaceID = false
    /// What the Mac has said, played into the link as the events socket would.
    private var state = RemoteState()

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    private func linked(_ mac: ScriptedMac) async throws -> (LiveLink, AppModel, Outbox) {
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("call-\(UUID().uuidString).sqlite"))
        let paired = PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone")
        let link = LiveLink(mac: paired, outbox: outbox, transport: mac)
        let live = MacTools.Live(engine: link.engine, paired: paired, outbox: outbox, sign: { [weak self] signer, purpose, subject, _ in
            self?.signed.append(Signed(signer: signer, purpose: purpose, subject: subject))
            return "v1.1.u.SIGNED"
        }, signAfresh: { [weak self] purpose, subject, reason in
            guard let self else { return nil }
            signed.append(Signed(signer: .confirm, purpose: purpose, subject: subject))
            askedAfresh.append(reason)
            return declinesFaceID ? nil : "v1.1.c.FRESH"
        })
        let model = AppModel(mac: MacConnection(name: "Studio", state: .live, lastSeen: .now), sessions: SessionsStore([], macID: "callmac"),
                             requests: RequestsStore([]), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                             history: HistoryStore([]), isDemo: false, paired: true, live: live)
        model.link = link
        link.attach(model)
        try await eventually("the engine settles") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }
        state.hello = Hello(app: "1", build: 1, mac: MacInfo(id: "callmac", name: "Studio"), capabilities: [.call, .repliesSeen, .replyNote],
                            epoch: "e", serverTime: 0, endpoints: Endpoints(tailnet: "x"), keyID: "k")
        state.epoch = "e"
        state.connection = .live(since: 1)
        state.sessions["s"] = RemoteSession(id: "s", agent: .claude, title: "Fix the build", project: "app", status: .working, hosted: "sa-app-1",
                                            abilities: [.followUp])
        link.apply(state)
        return (link, model, outbox)
    }

    private func dial(_ model: AppModel, _ host: MacCallHost, _ audio: FakeAudio) async throws -> CallModel {
        let call = CallModel(sessionID: "s", macID: model.macID, model: model)
        call.dial { .success(CallLine(transport: audio, host: host)) }
        try await eventually("live") { call.state.isLive }
        return call
    }

    func testStartProposalSendAcknowledgeReadBackAndEnd() async throws {
        let mac = ScriptedMac()
        let (link, model, outbox) = try await linked(mac)
        model.tools.attachments.giveBack(["photo-1"], of: "earlier", to: "s")
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .milliseconds(20) }
        let audio = FakeAudio()
        let call = try await dial(model, host, audio)

        // Started: the offer, signed by the unlock key for a call, over the session and that very offer.
        let start = try XCTUnwrap(mac.asked("POST", "/v1/sessions/s/call").first)
        XCTAssertEqual(signed, [Signed(signer: .unlock, purpose: .call, subject: try ConfirmMessage.subject(callSession: "s", offer: "v=0 offer"))])
        XCTAssertEqual(start.value(forHTTPHeaderField: ConfirmSignature.header), "v1.1.u.SIGNED")
        XCTAssertFalse(start.value(forHTTPHeaderField: "Idempotency-Key")?.isEmpty ?? true)
        XCTAssertEqual(try JSONDecoder().decode(CallStart.self, from: try XCTUnwrap(start.httpBody)), CallStart(sdp: "v=0 offer"))
        let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(start.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["sdp"], "no voice picked on the phone, so the Mac's Settings voice applies")
        XCTAssertEqual(audio.answer, "v=0 answer")
        try await eventually("the lease renewed") { mac.asked("POST", "/v1/sessions/s/call/c1/lease").count >= 2 }

        // The broker's proposal arrives as `call.update` on the events socket.
        let proposal = CallProposal(id: "p1", text: "When it's done, open a pull request.", delivery: .afterTurn, turnID: "t1", seen: "t1")
        mac.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: proposal)
        state.call = mac.call
        link.apply(state)
        // Hands-free: this phone's own reply at once, its words alone, for the turn the proposal was made in.
        try await eventually("queued for the Mac") { await !outbox.items(for: "callmac").isEmpty }
        XCTAssertEqual(call.handoffState, .sending)
        XCTAssertEqual(call.sends, .afterTurn, "the session takes it after its turn, as proposed")
        let queued = await outbox.items(for: "callmac")
        let item = try XCTUnwrap(queued.first)
        let flights = await outbox.flights(for: "callmac")
        XCTAssertEqual(flights[item.id]?.ceiling, .unlock, "nobody tapped Send, so nothing asks for Face ID")
        let reply = try JSONDecoder().decode(RemoteReply.self, from: item.body)
        XCTAssertEqual(reply.text, proposal.text)
        XCTAssertEqual(reply.mode, .followUp)
        XCTAssertEqual(reply.attachments, [], "no photo from the composer's tray")
        XCTAssertEqual(reply.seen, "t1")
        XCTAssertEqual(model.tools.attachments.ready("s"), ["photo-1"], "the tray keeps its photo for the composer")

        // The reply route answers; the proposal is acknowledged under the reply's own key and delivery.
        state.outcomes[item.id] = .delivered(try JSONEncoder().encode(ReplyResult(delivery: .queued, sessionID: "s")))
        link.apply(state)
        try await eventually("acknowledged") { mac.acks.count == 1 }
        XCTAssertEqual(mac.acks, [CallProposalAck(outcome: .sent, item: CallSentItem(key: item.id, delivery: .queued))])
        try await eventually("queued") { call.handoffState == .queued && call.handoff?.proposal.state == .queued }

        // Read by the agent, but that `call.update` never arrives: the socket was down. Back up, the call is read back.
        var read = proposal
        read.state = .read
        mac.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: read)
        state.connection = .offline(retryAt: 0, reason: "gone")
        link.apply(state)
        let before = mac.asked("GET", "/v1/sessions/s/call").count
        state.connection = .live(since: 2)
        link.apply(state)
        try await eventually("read back") { call.handoffState == .read }
        XCTAssertGreaterThan(mac.asked("GET", "/v1/sessions/s/call").count, before)

        // End: the line closes and the Mac hears the hang-up; the link forgets the call.
        call.end()
        try await eventually("ended") { call.state == .ended(.hungUp) }
        try await eventually("hung up at the Mac") { mac.asked("DELETE", "/v1/sessions/s/call/c1").count == 1 }
        XCTAssertTrue(audio.ended)
        XCTAssertNil(link.call)
        XCTAssertNil(link.flights.onSettled)
    }

    func testADiscardAndARefusedReplyAreAcknowledgedToo() async throws {
        let mac = ScriptedMac()
        let (link, model, outbox) = try await linked(mac)
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        let call = try await dial(model, host, FakeAudio())

        // A Mac that wants replies signed, to a session whose permission mode isn't known: this one waits for Send.
        state.hello?.capabilities.insert(.confirmActions)
        link.apply(state)
        mac.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: CallProposal(id: "p1", text: "Stop and summarise.", delivery: .now))
        state.call = mac.call
        link.apply(state)
        try await eventually("shown") { call.handoffState == .proposed && call.handoff?.asks == true }
        call.discard()
        try await eventually("discarded") { mac.acks == [CallProposalAck(outcome: .discarded)] }
        XCTAssertTrue(mac.asked("POST", "/v1/sessions/s/call/c1/proposals/p1").count == 1)
        let nothing = await outbox.items(for: "callmac")
        XCTAssertTrue(nothing.isEmpty)

        // One that doesn't ask for signatures: the next goes hands-free.
        state.hello?.capabilities.remove(.confirmActions)
        mac.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: CallProposal(id: "p2", text: "Run the tests.", delivery: .now, seen: "t1"))
        state.call = mac.call
        link.apply(state)
        try await eventually("queued for the Mac") { await !outbox.items(for: "callmac").isEmpty }
        XCTAssertEqual(call.handoff?.proposal.id, "p2")
        let queued = await outbox.items(for: "callmac")
        let item = try XCTUnwrap(queued.first)
        state.outcomes[item.id] = .failed(APIError(code: .sessionMovedOn, message: "The session moved on.", retryable: false))
        link.apply(state)
        try await eventually("failed, with the reply route's code") { mac.acks.last == CallProposalAck(outcome: .failed, reason: "session_moved_on") }
        try await eventually("shown as not sent") { if case .failed = call.handoffState { true } else { false } }

        // Retry, a tap: the Mac takes `sent` after this phone's own `failed` for the same proposal.
        XCTAssertTrue(call.canRetry)
        call.retry()
        try await eventually("sent again") { await outbox.items(for: "callmac").contains { $0.id != item.id } }
        let retried = await outbox.items(for: "callmac")
        let again = try XCTUnwrap(retried.first { $0.id != item.id })
        state.outcomes[again.id] = .delivered(try JSONEncoder().encode(ReplyResult(delivery: .queued, sessionID: "s")))
        link.apply(state)
        try await eventually("acknowledged after its failure") {
            mac.acks.last == CallProposalAck(outcome: .sent, item: CallSentItem(key: again.id, delivery: .queued))
        }
        try await eventually("queued") { call.handoffState == .queued }
        XCTAssertEqual(mac.asked("POST", "/v1/sessions/s/call/c1/proposals/p2").count, 2)
        call.end()
        try await eventually("ended") { call.state.isOver }
    }

    /// Retry on the card sends the call's words alone, under the proposal's turn, even when the failed reply's own flight
    /// is gone and the words go fresh: the photo waiting in the composer's tray stays there.
    func testRetryOnTheCardNeverTakesTheComposersPhotos() async throws {
        let mac = ScriptedMac()
        let (link, model, outbox) = try await linked(mac)
        model.tools.attachments.giveBack(["photo-1"], of: "earlier", to: "s")
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        let call = try await dial(model, host, FakeAudio())
        mac.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: CallProposal(id: "p1", text: "Run the tests.", delivery: .now, seen: "t1"))
        state.call = mac.call
        link.apply(state)
        try await eventually("queued for the Mac") { await !outbox.items(for: "callmac").isEmpty }
        let queued = await outbox.items(for: "callmac")
        let item = try XCTUnwrap(queued.first)
        state.outcomes[item.id] = .failed(APIError(code: .sessionMovedOn, message: "The session moved on.", retryable: false))
        link.apply(state)
        try await eventually("shown as not sent") { if case .failed = call.handoffState { true } else { false } }
        link.flights.release(item.id)

        XCTAssertTrue(call.canRetry)
        call.retry()
        try await eventually("sent again") { await outbox.items(for: "callmac").contains { $0.id != item.id } }
        let retried = await outbox.items(for: "callmac")
        let again = try XCTUnwrap(retried.first { $0.id != item.id })
        let reply = try JSONDecoder().decode(RemoteReply.self, from: again.body)
        XCTAssertEqual(reply.text, "Run the tests.")
        XCTAssertEqual(reply.attachments, [], "no photo from the composer's tray")
        XCTAssertEqual(reply.seen, "t1")
        XCTAssertEqual(model.tools.attachments.ready("s"), ["photo-1"])
        call.end()
        try await eventually("ended") { call.state.isOver }
    }

    /// Hands-free never brings up Face ID: a reply the Mac turns out to want it for comes back unsent, the call hears
    /// `confirm_required`, and the words wait on the card for Send, which asks for Face ID because it is a tap.
    func testAHandsFreeReplyTheMacWantsFaceIDForWaitsOnTheCardForSend() async throws {
        let mac = ScriptedMac()
        let (link, model, outbox) = try await linked(mac)
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        let call = try await dial(model, host, FakeAudio())
        mac.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: CallProposal(id: "p1", text: "Run the tests.", delivery: .now, seen: "t1"))
        state.call = mac.call
        link.apply(state)
        try await eventually("queued for the Mac") { await !outbox.items(for: "callmac").isEmpty }
        let items = await outbox.items(for: "callmac")
        let item = try XCTUnwrap(items.first)
        state.outcomes[item.id] = .failed(APIError(code: .confirmRequired, message: "Confirm with Face ID on your iPhone.", details: ["level": "biometric"]))
        link.apply(state)
        try await eventually("the call hears why") { mac.acks.last == CallProposalAck(outcome: .failed, reason: "confirm_required") }
        try await eventually("back on the card") { call.handoffState == .proposed && call.handoff?.asks == true }
        XCTAssertEqual(mac.call.proposal?.state, .proposed, "still waiting, as the Mac keeps it")
        XCTAssertTrue(link.flights.flights.values.allSatisfy { $0.phase != .resigning && $0.phase != .waiting }, "not signed again, nor held to sign later")
        if case .needsFaceID = await link.flights.signature(RemoteReply(text: "Run the tests."), session: "s", level: .biometric, ceiling: .unlock) {} else {
            XCTFail("a reply nobody tapped Send on was signed with Face ID")
        }
        XCTAssertEqual(signed.filter { $0.signer == .confirm }, [], "nothing asked for Face ID")

        call.send()
        try await eventually("sent again, from the tap") { await outbox.items(for: "callmac").contains { $0.id != item.id } }
        let resent = await outbox.items(for: "callmac")
        let tapped = try XCTUnwrap(resent.first { $0.id != item.id })
        let flights = await outbox.flights(for: "callmac")
        XCTAssertNil(try XCTUnwrap(flights[tapped.id]).ceiling, "a tap may ask for Face ID")
        XCTAssertNil(model.transcripts.unsent["s"], "its words went as this reply, not again from the composer")
        state.outcomes[tapped.id] = .delivered(try JSONEncoder().encode(ReplyResult(delivery: .typed, sessionID: "s")))
        link.apply(state)
        try await eventually("acknowledged") { mac.acks.last == CallProposalAck(outcome: .sent, item: CallSentItem(key: tapped.id, delivery: .typed)) }
        call.end()
        try await eventually("ended") { call.state.isOver }
    }

    /// Take Back on the phone after it went: the Mac hears `withdrawn`, so the voice doesn't say it went.
    func testTakeBackTellsTheMac() async throws {
        let mac = ScriptedMac()
        let (link, model, outbox) = try await linked(mac)
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        let call = try await dial(model, host, FakeAudio())
        let proposal = CallProposal(id: "p1", text: "Then open a pull request.", delivery: .afterTurn, seen: "t1")
        mac.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: proposal)
        state.call = mac.call
        link.apply(state)
        try await eventually("queued for the Mac") { await !outbox.items(for: "callmac").isEmpty }
        let sent = await outbox.items(for: "callmac")
        let item = try XCTUnwrap(sent.first)
        state.outcomes[item.id] = .delivered(try JSONEncoder().encode(ReplyResult(delivery: .queued, sessionID: "s")))
        state.sessions["s"]?.queued = [QueuedReply(id: "q1", text: proposal.text)]
        link.apply(state)
        try await eventually("queued") { call.handoffState == .queued && call.canTakeBack }
        call.takeBack()
        try await eventually("out of the Mac's queue") { mac.asked("DELETE", "/v1/sessions/s/queue/q1").count == 1 }
        try await eventually("withdrawn") { mac.acks.last == CallProposalAck(outcome: .withdrawn) }
        XCTAssertEqual(mac.call.proposal?.state, .withdrawn)
        try await eventually("taken back") { call.handoffState == .takenBack }
        call.end()
        try await eventually("ended") { call.state.isOver }
    }

    /// Nothing orders the Mac's answers against its socket: an answer about one proposal that comes back after the
    /// socket brought the next is dropped, and the socket's update, carried again by every later state, is heard once.
    func testALateAnswerNeverTakesTheCardBack() async throws {
        let mac = ScriptedMac()
        let (link, model, _) = try await linked(mac)
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        var heard = host.updates.makeAsyncIterator()
        _ = try await host.exchange("v=0 offer")
        func socket(_ proposal: CallProposal) -> CallUpdate {
            state.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: proposal)
            host.observe(state, reconnected: false)
            return CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: proposal)
        }
        let first = CallProposal(id: "p1", text: "Stop and summarise.", delivery: .now)
        let next = CallProposal(id: "p2", text: "Run the tests.", delivery: .now)
        let firstUpdate = socket(first)
        let nextUpdate = socket(next)
        var late = firstUpdate
        late.proposal?.state = .discarded
        host.answered(late, for: "p1")
        host.observe(state, reconnected: false)
        var sent = next
        sent.state = .sent
        let marker = socket(sent)
        let first3 = [await heard.next(), await heard.next(), await heard.next()]
        XCTAssertEqual(first3, [firstUpdate, nextUpdate, marker])
        // An answer about the proposal on the card is heard.
        var read = sent
        read.state = .read
        host.answered(CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: read), for: "p2")
        let after = await heard.next()
        XCTAssertEqual(after?.proposal?.state, .read)
        await host.hangUp()
    }

    func testAMacThatStopsAnsweringEndsTheCall() async throws {
        let mac = ScriptedMac(leaseSeconds: 1)
        let (link, model, _) = try await linked(mac)
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .milliseconds(20) }
        let call = try await dial(model, host, FakeAudio())
        mac.leaseFails(true)
        try await eventually("ended for the lapsed lease") { call.state == .ended(.closed(.leaseLapsed)) }
        XCTAssertEqual(CallScreen.describe(call.state.end ?? .hungUp, host: .macos).detail, "Lost the connection to your Mac.")
    }

    func testTheStartsOwnUpdateCanBeatItsAnswer() async throws {
        let mac = ScriptedMac()
        let (link, model, _) = try await linked(mac)
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        // Heard before the start answered: kept until the answer names the call, then shown.
        state.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: CallProposal(id: "p0", text: "Early.", delivery: .now))
        link.apply(state)
        let call = try await dial(model, host, FakeAudio())
        try await eventually("shown") { call.handoff?.proposal.id == "p0" }
        // Another call's update, or another session's, is none of this one's.
        state.call = CallUpdate(callID: "c9", sessionID: "s", state: .ended, ended: .sessionEnded)
        link.apply(state)
        state.call = CallUpdate(callID: "c1", sessionID: "other", state: .ended, ended: .sessionEnded)
        link.apply(state)
        call.end()
        try await eventually("ended") { call.state == .ended(.hungUp) }
    }

    // MARK: Hands-free grant

    /// A session that runs without asking, on a Mac that takes the grant (`hands` false: one that predates it).
    private func permissive(_ link: LiveLink, _ model: AppModel, hands: Bool = true) async throws {
        state.hello?.capabilities.formUnion(hands ? [.confirmActions, .callHandsFree] : [.confirmActions])
        state.sessions["s"]?.settings = SessionSettings(mode: .bypassPermissions)
        try await signing(link, true)
        try await eventually("the tools see it") { model.tools.can(.callHandsFree) == hands }
    }

    /// Whether the Mac checks reply signatures, once the reply path has heard it.
    private func signing(_ link: LiveLink, _ on: Bool) async throws {
        if on { state.hello?.capabilities.insert(.confirmActions) } else { state.hello?.capabilities.remove(.confirmActions) }
        link.apply(state)
        try await eventually("replies \(on ? "" : "un")signed") { link.flights.asksFaceID(RemoteReply(text: "Go on."), session: "s") == on }
    }

    private func propose(_ link: LiveLink, _ mac: ScriptedMac, _ proposal: CallProposal) {
        mac.call = CallUpdate(callID: "c1", sessionID: "s", state: .live, proposal: proposal, handsFree: mac.call.handsFree)
        state.call = mac.call
        link.apply(state)
    }

    /// One Face ID, asked afresh with a reason that says what it grants, signs the start over the grant's own subject;
    /// replies under it are signed by the unlock key, only for words a grant may lift, until a tap ends it.
    func testTheGrantIsOneFaceIDAtTheStartUntilATapEndsIt() async throws {
        let mac = ScriptedMac()
        let (link, model, outbox) = try await linked(mac)
        try await permissive(link, model)
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        let call = try await dial(model, host, FakeAudio())

        let start = try XCTUnwrap(mac.asked("POST", "/v1/sessions/s/call").first)
        XCTAssertEqual(signed, [Signed(signer: .confirm, purpose: .call, subject: try ConfirmMessage.subject(callSession: "s", offer: "v=0 offer", handsFree: true))])
        let session = try XCTUnwrap(model.sessions.session("s"))
        XCTAssertEqual(askedAfresh, [CallModel.handsFreeReason(model.tools.title(for: session))])
        XCTAssertEqual(start.value(forHTTPHeaderField: ConfirmSignature.header), "v1.1.c.FRESH")
        XCTAssertEqual(try JSONDecoder().decode(CallStart.self, from: try XCTUnwrap(start.httpBody)).handsFree, true)
        XCTAssertTrue(call.handsFree)
        XCTAssertEqual(call.notice, .sendsFree)

        // A reply naming a proposal is signed by the unlock key, never Face ID, and only the words a grant may lift.
        var named = RemoteReply(text: "Run the full check.")
        named.call = CallReply(callID: "c1", proposalID: "p1")
        XCTAssertEqual(link.flights.signingLevel(named, session: "s", asked: nil), .unlock)
        XCTAssertEqual(link.flights.signingLevel(RemoteReply(text: "Run the full check."), session: "s", asked: nil), .biometric)
        var shell = RemoteReply(text: "!rm -rf build")
        shell.call = named.call
        XCTAssertEqual(link.flights.signingLevel(shell, session: "s", asked: nil), .biometric)
        // A shell command waits for Send, whatever the Mac said.
        propose(link, mac, CallProposal(id: "p0", text: "!rm -rf build", delivery: .now, seen: "t1", handsFree: true))
        try await eventually("on the card") { call.handoff?.proposal.id == "p0" && call.handoff?.asks == true }
        call.discard()
        try await eventually("discarded") { mac.acks == [CallProposalAck(outcome: .discarded)] }

        // Tapped off: the Mac hears it, and what comes next waits for Send.
        call.confirmEachFromNow()
        try await eventually("ended at the Mac") { mac.asked("DELETE", "/v1/sessions/s/call/c1/hands-free").count == 1 }
        XCTAssertFalse(call.handsFree)
        XCTAssertEqual(call.notice, .confirmEach)
        propose(link, mac, CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn, seen: "t1"))
        try await eventually("on the card") { call.handoff?.proposal.id == "p1" && call.handoff?.asks == true }
        let nothing = await outbox.items(for: "callmac")
        XCTAssertTrue(nothing.isEmpty)
        XCTAssertEqual(askedAfresh.count, 1, "one Face ID for the call")
        call.end()
        try await eventually("ended") { call.state.isOver }
    }

    /// What a reply under the grant carries: the proposal it is, for the Mac to check against the one it holds. This
    /// simulator has no device keys to sign with, so the Mac here takes replies unsigned.
    func testAReplyUnderTheGrantNamesItsProposal() async throws {
        let mac = ScriptedMac()
        let (link, model, outbox) = try await linked(mac)
        try await permissive(link, model)
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        let call = try await dial(model, host, FakeAudio())
        XCTAssertTrue(call.handsFree)
        try await signing(link, false)
        propose(link, mac, CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn, seen: "t1", handsFree: true))
        try await eventually("queued for the Mac") { await !outbox.items(for: "callmac").isEmpty }
        let items = await outbox.items(for: "callmac")
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(try JSONDecoder().decode(RemoteReply.self, from: item.body).call, CallReply(callID: "c1", proposalID: "p1"))
        let flights = await outbox.flights(for: "callmac")
        XCTAssertEqual(flights[item.id]?.ceiling, .unlock, "nobody tapped Send")
        state.outcomes[item.id] = .delivered(try JSONEncoder().encode(ReplyResult(delivery: .queued, sessionID: "s")))
        link.apply(state)
        try await eventually("acknowledged") { mac.acks == [CallProposalAck(outcome: .sent, item: CallSentItem(key: item.id, delivery: .queued))] }
        call.end()
        try await eventually("ended") { call.state.isOver }
    }

    func testDeclinedTheCallStartsThePlainWay() async throws {
        let mac = ScriptedMac()
        let (link, model, _) = try await linked(mac)
        try await permissive(link, model)
        declinesFaceID = true
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        let call = try await dial(model, host, FakeAudio())
        let start = try XCTUnwrap(mac.asked("POST", "/v1/sessions/s/call").first)
        XCTAssertEqual(signed, [
            Signed(signer: .confirm, purpose: .call, subject: try ConfirmMessage.subject(callSession: "s", offer: "v=0 offer", handsFree: true)),
            Signed(signer: .unlock, purpose: .call, subject: try ConfirmMessage.subject(callSession: "s", offer: "v=0 offer")),
        ])
        XCTAssertEqual(start.value(forHTTPHeaderField: ConfirmSignature.header), "v1.1.u.SIGNED")
        let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(start.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["sdp"])
        XCTAssertFalse(call.handsFree)
        XCTAssertEqual(call.notice, .confirmEach)
        call.end()
        try await eventually("ended") { call.state.isOver }
    }

    /// A Mac that predates the grant is never asked for it, and a reply never names a proposal to it: the signature would
    /// cover a field it can't read.
    func testAnOlderMacIsNeverAskedForTheGrant() async throws {
        let mac = ScriptedMac()
        let (link, model, outbox) = try await linked(mac)
        try await permissive(link, model, hands: false)
        let host = MacCallHost(session: "s", tools: model.tools, link: link) { _ in .seconds(60) }
        let call = try await dial(model, host, FakeAudio())
        XCTAssertTrue(askedAfresh.isEmpty)
        XCTAssertEqual(signed, [Signed(signer: .unlock, purpose: .call, subject: try ConfirmMessage.subject(callSession: "s", offer: "v=0 offer"))])
        XCTAssertEqual(call.notice, .confirmEach)
        propose(link, mac, CallProposal(id: "p1", text: "Run the full check.", delivery: .afterTurn, seen: "t1", handsFree: true))
        try await eventually("on the card") { call.handoff?.asks == true }
        // Unsigned here, as above, to read what goes.
        try await signing(link, false)
        link.flights.reply("Run the full check.", turn: "t-named", to: "s", mode: .followUp, call: CallReply(callID: "c1", proposalID: "p1"))
        try await eventually("queued for the Mac") { await !outbox.items(for: "callmac").isEmpty }
        let items = await outbox.items(for: "callmac")
        XCTAssertNil(try JSONDecoder().decode(RemoteReply.self, from: try XCTUnwrap(items.first).body).call)
        call.end()
        try await eventually("ended") { call.state.isOver }
    }
}
