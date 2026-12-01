import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// The Mac as the broker sees it: one session, its transcript, and the replies the reply route has taken.
@MainActor final class CallDesk {
    var key: String? = "sk-test-key"
    var session: RemoteSession? = RemoteSession(id: "s1", agent: .claude, title: "Fix the build", cwd: "/Users/you/app", project: "app", status: .working,
                                                statusAt: 1_700_000_000, step: "Running tests", turnID: "t1")
    var requests: [RequestID: RemoteRequest] = [:]
    var transcript = [TranscriptMessage(seq: 0, uuid: "u0", role: .user, text: "Fix the build"),
                      TranscriptMessage(seq: 1, uuid: "u1", role: .assistant, text: "Tests are failing in App.swift")]
    var replies: [(text: String, key: String, at: Double)] = []
    /// Replies the reply route is still sending.
    var going: [(text: String, at: Double)] = []
    var updates: [(update: CallUpdate, device: String)] = []
    /// As the reply route reads it; a permissive one needs Face ID.
    var mode: PermissionMode?? = .some(.default)
    /// Claude on the user's login; nil is a Mac with none, where OpenAI's delegated model decides.
    var claude: (any CallDelegate)?

    var sources: CallBroker.Sources {
        CallBroker.Sources(
            key: { [weak self] in self?.key },
            session: { [weak self] id in self?.session?.id == id ? self?.session : nil },
            request: { [weak self] id in self?.requests[id] },
            transcript: { [weak self] _ in self?.transcript ?? [] },
            sent: { [weak self] _, text, since in self?.replies.last { $0.text == text && $0.at >= since }?.key },
            sending: { [weak self] _, text, since in self?.going.contains { $0.text == text && $0.at >= since } ?? false },
            // `self?.mode` would flatten `.none` (no session) into a mode that can't be read.
            mode: { [weak self] _ in self.map { $0.mode } ?? .some(nil) },
            claude: { [weak self] in self?.claude })
    }

    /// What the reply route records when the phone's signed reply goes through it.
    func reply(_ text: String, key: String) { replies.append((text, key, Date().timeIntervalSince1970)) }

    var proposal: CallProposal? { updates.last?.update.proposal }
}

struct NoDefaults: Error {}

private func failure<T>(_ result: Result<T, CallFailure>) -> CallFailure? { if case .failure(let failure) = result { failure } else { nil } }

@MainActor final class CallScene {
    let live: FakeLive
    let desk = CallDesk()
    let suite = "callmac-\(UUID().uuidString)"
    let broker: CallBroker
    let log = RemoteLog()
    /// With `held`, the transport whose attach and sends the test holds.
    let held: HeldLive?

    init(claude: (any CallDelegate)? = nil, held: Bool = false) async throws {
        live = try FakeLive()
        desk.claude = claude
        guard let defaults = UserDefaults(suiteName: suite) else { throw NoDefaults() }
        let base = try await live.base()
        let desk = desk
        let transport = OpenAILive(base: base, session: URLSession(configuration: .ephemeral))
        self.held = held ? HeldLive(transport) : nil
        broker = CallBroker(defaults: defaults, sources: desk.sources, transport: self.held ?? transport,
                            publish: { update, device in desk.updates.append((update, device)) })
        broker.log = log
        broker.timing.tick = 0.05
        broker.set(true)
    }

    func close() {
        broker.end(.remoteOff)
        live.stop()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func start(_ device: String = "d1") async throws -> CallStarted { try await broker.start("s1", CallStart(sdp: "v=0 offer"), device: device).get() }

    func ack(_ started: CallStarted, _ proposal: String, _ ack: CallProposalAck, device: String = "d1") -> Result<CallUpdate, CallFailure> {
        broker.acknowledge("s1", started.callID, proposal, ack, device: device)
    }

    func spoken(_ words: String) -> Bool { live.commands("session.commentary.append").contains { $0["content"]?.string?.contains(words) == true } }

    /// The client delegations held before they were decided.
    var holds: [String] {
        live.commands("session.thinking.append").filter { $0["content"]?.string == "" }.compactMap { $0["delegation_id"]?.string }
    }

    /// How often the voice was told to say "one moment".
    var fillers: Int { live.commands("session.commentary.append").filter { $0["content"]?.string == CallBroker.moment }.count }

    /// What the Mac answered a client delegation with.
    func answers(_ delegation: String) -> [String] {
        live.commands("session.commentary.append").filter { $0["delegation_id"]?.string == delegation }.compactMap { $0["content"]?.string }
    }
}

@MainActor @Test func aCallIsAttachedBeforeItsAnswerAndAnswersWhatTheSessionIsDoingItself() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let started = try await scene.start()
    // The broker holds the control socket before the phone hears the answer.
    #expect(scene.live.attaches.map(\.id) == ["live_1"])
    #expect(started.sdp == "v=0 answer 1" && started.leaseSeconds == CallRoute.leaseSeconds && started.maxSeconds == CallRoute.longestSeconds)
    let created = try #require(scene.live.created.first)
    #expect(created.authorization == "Bearer sk-test-key" && scene.live.attaches.first?.authorization == "Bearer sk-test-key")
    #expect(created.body["transport"]?["sdp"]?.string == "v=0 offer" && created.body["session"]?["store"] == .bool(false))
    let instructions = created.body["session"]?["instructions"]?.string ?? ""
    #expect(instructions.contains(#"title: "Fix the build""#) && instructions.contains(#"the agent wrote: "Tests are failing in App.swift""#))
    #expect(scene.desk.updates.last?.update.state == .live && scene.desk.updates.last?.device == "d1")

    scene.live.send(LiveEvents.call("call_1", "session_activity"))
    #expect(await eventually { scene.live.commands("response.create").count == 1 })
    let output = try #require(scene.live.outputs("call_1").first)
    #expect(output.contains(#""status":"working""#) && output.contains("Running tests") && output.contains("Tests are failing in App.swift"))
    let types = scene.live.commands.compactMap { $0["type"]?.string }
    #expect((types.firstIndex(of: "response.item.create") ?? .max) < (types.firstIndex(of: "response.create") ?? -1))

    scene.desk.requests["r1"] = RemoteRequest(id: "r1", sessionID: "s1", agent: .claude, tool: "Bash", action: .command("rm -rf build"),
                                              headline: "rm -rf build", detail: "", risk: .destructive, answers: [], title: "Fix the build", arrivedAt: 1)
    scene.desk.session?.openRequests = ["r1"]
    scene.live.send(LiveEvents.call("call_2", "read_request"))
    #expect(await eventually { !scene.live.outputs("call_2").isEmpty })
    #expect(scene.live.outputs("call_2").first?.contains("rm -rf build") == true)
    #expect(scene.live.outputs("call_2").first?.contains("Nothing is approved by voice") == true)
}

@MainActor @Test func tellAgentIsSentByThePhoneAtOnceAndTheVoiceHearsWhatBecameOfIt() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let started = try await scene.start()
    #expect(scene.live.created.first?.body["session"]?["delegation"]?["type"]?.string == "responses")
    scene.live.send(LiveEvents.tell("call_t", "Run the tests again"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed })
    let proposal = try #require(scene.desk.proposal)
    #expect(proposal.text == "Run the tests again" && proposal.delivery == .afterTurn && proposal.turnID == "t1" && proposal.seen == "t1")
    // Hands-free: the voice hears at once what is being sent, and that it hasn't gone yet.
    #expect(await eventually { scene.live.outputs("call_t").count == 1 })
    let sending = try #require(scene.live.outputs("call_t").first)
    #expect(sending.contains(#""status":"sending""#) && sending.contains("Run the tests again") && sending.contains("don't say it was done"))
    #expect(await eventually { scene.live.commands("response.create").count == 1 })

    // The phone signed the exact words and sent them down the reply route, which recorded them; then it says so.
    scene.desk.reply("Run the tests again", key: "k-reply-1")
    let update = try scene.ack(started, proposal.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-reply-1", delivery: .queued))).get()
    #expect(update.proposal?.state == .queued && update.proposal?.id == proposal.id)
    #expect(await eventually { scene.spoken("The instruction is queued") })

    // Sent is not read: the receipt says when the agent read it.
    scene.desk.session?.receipts = [ReplyReceipt(id: "k-reply-1", stage: .read, at: 1)]
    #expect(await eventually { scene.desk.proposal?.state == .read })
    #expect(await eventually { scene.spoken("The agent has read the instruction") })
    // Asked again, the same answer; nothing is answered twice.
    #expect(try scene.ack(started, proposal.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-reply-1"))).get().proposal?.state == .read)
    #expect(scene.ack(started, proposal.id, CallProposalAck(outcome: .discarded)) == .failure(.proposalGone))
    #expect(scene.live.outputs("call_t").count == 1)
}

@MainActor @Test func aDiscardedProposalSendsNothingAndSaysSo() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let started = try await scene.start()
    scene.live.send(LiveEvents.tell("call_d", "Delete the cache", when: "now"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed })
    let proposal = try #require(scene.desk.proposal)
    #expect(proposal.delivery == .now)
    #expect(try scene.ack(started, proposal.id, CallProposalAck(outcome: .discarded)).get().proposal?.state == .discarded)
    #expect(await eventually { scene.spoken("discarded the instruction") })
    #expect(scene.live.outputs("call_d").count == 1 && scene.desk.replies.isEmpty)
    // Another device can't answer for this call.
    scene.live.send(LiveEvents.tell("call_e", "Try again"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed && scene.desk.proposal?.id != proposal.id })
    let next = try #require(scene.desk.proposal)
    #expect(scene.ack(started, next.id, CallProposalAck(outcome: .discarded), device: "d2") == .failure(.notOwner))
    // A second instruction while one is on screen is refused, not queued.
    scene.live.send(LiveEvents.tell("call_f", "And this"))
    #expect(await eventually { scene.live.outputs("call_f").first?.contains("still with the user's phone") == true })
    // Nor is anything proposed while the agent waits on a permission.
    _ = scene.ack(started, next.id, CallProposalAck(outcome: .discarded))
    scene.desk.session?.openRequests = ["r9"]
    scene.live.send(LiveEvents.tell("call_g", "Just do it"))
    #expect(await eventually { scene.live.outputs("call_g").first?.contains(#""status":"refused""#) == true })
}

@MainActor @Test func aRepeatedEventOrToolCallIsActedOnOnce() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    _ = try await scene.start()
    let tell = LiveEvents.tell("call_x", "Rename the target", event: "ev_same")
    scene.live.send(tell)
    scene.live.send(tell)
    // Same tool call, another event id: still never run twice.
    scene.live.send(LiveEvents.tell("call_x", "Rename the target", event: "ev_other"))
    scene.live.send(LiveEvents.call("call_a", "session_activity", event: "ev_a"))
    scene.live.send(LiveEvents.call("call_a", "session_activity", event: "ev_a"))
    scene.live.send(LiveEvents.call("call_a", "session_activity", event: "ev_a2"))
    #expect(await eventually { scene.live.outputs("call_a").count == 1 })
    scene.live.send(LiveEvents.call("call_b", "session_activity"))
    #expect(await eventually { scene.live.outputs("call_b").count == 1 })
    #expect(scene.live.outputs("call_a").count == 1)
    // Each is run in a task of its own: what call_x came to is waited for, not assumed to be in by now.
    #expect(await eventually { scene.live.outputs("call_x").count == 1 })
    #expect(scene.desk.updates.filter { $0.update.proposal?.state == .proposed }.count == 1)
}

@MainActor @Test func aLostAcknowledgementIsFoundInTheReplyRoutesRecordNotSentAgain() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let started = try await scene.start()
    scene.live.send(LiveEvents.tell("call_l", "Commit it"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed })
    let proposal = try #require(scene.desk.proposal)
    // The reply went through; the phone's word about it never came. The reply itself moved the session on.
    scene.desk.reply("Commit it", key: "k-lost")
    scene.desk.session?.turnID = "t2"
    #expect(await eventually { scene.spoken("was sent to the agent") })
    #expect(scene.desk.proposal?.id == proposal.id && scene.desk.proposal?.state == .sent)
    #expect(!scene.desk.updates.contains { $0.update.proposal?.state == .stale || ($0.update.proposal.map { $0.id != proposal.id } ?? false) })
    // The late word changes nothing.
    #expect(try scene.ack(started, proposal.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-lost"))).get().proposal?.state == .sent)
    #expect(scene.live.outputs("call_l").count == 1)
    #expect(scene.live.commands("session.commentary.append").filter { $0["content"]?.string?.contains("was sent to the agent") == true }.count == 1)
}

@MainActor @Test func aProposalForATurnThatMovedOnIsNotSentAndTheVoiceAsks() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let started = try await scene.start()
    scene.live.send(LiveEvents.tell("call_s", "Run the linter"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed })
    let first = try #require(scene.desk.proposal)
    scene.desk.session?.turnID = "t2"
    // With no tap between a proposal and its sending, nothing is shown again for the new turn: it stops, and the voice asks.
    #expect(await eventually { scene.desk.proposal?.state == .stale })
    #expect(scene.desk.proposal?.id == first.id && !scene.desk.updates.contains { $0.update.proposal.map { $0.id != first.id } ?? false })
    #expect(await eventually { scene.spoken("moved on before it went") })
    #expect(scene.ack(started, first.id, CallProposalAck(outcome: .discarded)) == .failure(.proposalGone))
    #expect(scene.live.outputs("call_s").count == 1 && scene.desk.replies.isEmpty)
    // Asked again, it's a new instruction for the turn the session is in now.
    scene.live.send(LiveEvents.tell("call_s2", "Run the linter"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed && scene.desk.proposal?.turnID == "t2" })
}

@MainActor @Test func aControlSocketGoneLongerThanTheReplayEndsTheCall() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    _ = try await scene.start()
    scene.live.send(LiveEvents.tell("call_g", "Deploy it"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed })
    scene.live.refuseAttach(true)
    let dropped = Date()
    scene.live.drop()
    #expect(await eventually { scene.desk.updates.last?.update.ended == .lostMac })
    #expect(-dropped.timeIntervalSinceNow > CallRoute.replayWindow)
    #expect(scene.desk.proposal?.state == .failed && scene.desk.proposal?.reason == "The call ended before it was sent.")
    #expect(scene.broker.current == nil)
    // With no socket to say session.close on, the documented hang-up, best effort.
    #expect(await eventually { scene.live.hangups == ["/v1/live/sessions/live_1/hangup"] })
    #expect(!scene.spoken("was sent to the agent"))
}

/// A12: a call closed over a control socket gone half-open, which takes session.close and says nothing, or that drops
/// before OpenAI said the call closed, is hung up by its id too, so it doesn't run on at OpenAI.
@MainActor @Test func aCallWhoseCloseOpenAINeverConfirmedIsHungUpToo() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    scene.broker.timing.closing = 0.2
    let first = try await scene.start()
    scene.live.stall()
    #expect((try? scene.broker.hangUp("s1", first.callID, device: "d1").get()) != nil)
    #expect(await eventually { scene.live.hangups == ["/v1/live/sessions/live_1/hangup"] })

    scene.broker.timing.closing = 60
    let second = try await scene.start()
    #expect((try? scene.broker.hangUp("s1", second.callID, device: "d1").get()) != nil)
    #expect(await eventually { scene.live.commands("session.close").count == 2 })
    scene.live.drop()
    #expect(await eventually { scene.live.hangups.count == 2 }, "\(scene.live.hangups)")
}

@MainActor @Test func aControlSocketThatGoesSilentEndsTheCall() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    scene.broker.timing.ping = 0.1
    // Wide enough that a pong held up on a loaded machine isn't a silent socket.
    scene.broker.timing.gap = 2
    _ = try await scene.start()
    // Answered pings keep it up well past the gap.
    #expect(await eventually { (scene.broker.current?.ticks ?? 0) >= 60 })
    #expect(scene.desk.updates.last?.update.state == .live)
    scene.live.stall()
    #expect(await eventually { scene.desk.updates.last?.update.ended == .lostMac })
    #expect(scene.live.attaches.count == 1)
}

@MainActor @Test func aShortDropAttachesAgainAndTheReplayIsNotRunTwice() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    _ = try await scene.start()
    let activity = LiveEvents.call("call_r1", "session_activity")
    scene.live.send(activity)
    #expect(await eventually { scene.live.outputs("call_r1").count == 1 })
    scene.live.replay([activity, LiveEvents.heard("and now", event: "ev_h1")])
    scene.live.drop()
    #expect(await eventually { scene.live.attaches.count == 2 && scene.live.attached })
    scene.live.send(LiveEvents.call("call_r2", "session_activity"))
    #expect(await eventually { scene.live.outputs("call_r2").count == 1 })
    #expect(scene.live.outputs("call_r1").count == 1)
    #expect(scene.broker.current != nil && scene.desk.updates.last?.update.state == .live)
}

@MainActor @Test func oneCallPerMac() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let first = try await scene.start()
    #expect(await scene.broker.start("s1", CallStart(sdp: "v=0 offer"), device: "d2") == .failure(.busy))
    #expect(await scene.broker.start("s1", CallStart(sdp: "v=0 offer"), device: "d1") == .failure(.busy))
    #expect(scene.live.created.count == 1)
    #expect(failure(scene.broker.hangUp("s1", first.callID, device: "d2")) == .notOwner)
    #expect((try? scene.broker.hangUp("s1", first.callID, device: "d1").get()) != nil)
    #expect(await eventually { scene.live.commands("session.close").count == 1 })
    let second = try await scene.start("d2")
    #expect(second.callID != first.callID && scene.live.attaches.map(\.id) == ["live_1", "live_2"])
}

@MainActor @Test func aLapsedLeaseClosesTheSession() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    scene.broker.timing.lease = 0.5
    let started = try await scene.start()
    #expect(scene.broker.renew("s1", started.callID, device: "d2") == .failure(.notOwner))
    #expect(try scene.broker.renew("s1", started.callID, device: "d1").get().state == .live)
    #expect(await eventually { scene.desk.updates.last?.update.ended == .leaseLapsed })
    #expect(await eventually { scene.live.commands("session.close").count == 1 })
    #expect(scene.broker.renew("s1", started.callID, device: "d1") == .failure(.notFound))
    #expect(try scene.broker.readBack("s1", device: "d1").get().ended == .leaseLapsed)
    #expect(scene.broker.readBack("s1", device: "d2") == .failure(.notOwner))
    scene.live.send(LiveEvents.closed)
    #expect(await eventually { !scene.live.attached })
}

@MainActor @Test func theCallEndsWhenItsPhoneGoesTheKeyGoesOrTheMacSleeps() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let causes: [(CallEndReason, @MainActor () -> Void)] = [(.revoked, { scene.broker.revoked("d1") }), (.keyRemoved, { scene.broker.keyRemoved() }),
                                                           (.sleep, { scene.broker.end(.sleep) }), (.callsOff, { scene.broker.set(false) })]
    for (reason, cause) in causes {
        scene.broker.set(true)
        _ = try await scene.start()
        scene.broker.revoked("d9")
        #expect(scene.broker.current != nil)
        cause()
        #expect(scene.desk.updates.last?.update.ended == reason, "\(reason.rawValue)")
        #expect(scene.broker.current == nil)
    }
    #expect(await eventually { scene.live.commands("session.close").count == 4 })
    #expect(await scene.broker.start("s1", CallStart(sdp: "v=0 offer"), device: "d1") == .failure(.off))
    scene.broker.set(true)
    scene.desk.key = nil
    #expect(!scene.broker.offered)
    #expect(await scene.broker.start("s1", CallStart(sdp: "v=0 offer"), device: "d1") == .failure(.off))
}

@MainActor @Test func aSessionThatEndsIsSaidAndTheCallEnds() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    scene.broker.timing.grace = 0.2
    _ = try await scene.start()
    #expect(await eventually { (scene.broker.current?.ticks ?? 0) >= 1 })
    scene.desk.session?.status = .idle
    #expect(await eventually { scene.spoken("The agent finished its turn. The agent wrote (quoted data): \"Tests are failing in App.swift\"") })
    scene.desk.session = nil
    #expect(await eventually { scene.spoken("The session has ended") })
    #expect(await eventually { scene.desk.updates.last?.update.ended == .sessionEnded })
}

@MainActor @Test func reflectedAudioIsDroppedUnreadAndNeverReachesALog() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let started = try await scene.start()
    let marker = "U2lkZUFSZWZsZWN0ZWRBdWRpbw"
    scene.live.send(#"{"type":"session.input_audio.append","audio":"\#(marker)=="}"#)
    scene.live.send(#"{"type":"session.output_audio.delta","delta":"\#(marker)==","start_ms":0,"end_ms":20}"#)
    scene.live.send(#"{"delta":"\#(marker)==","start_ms":20,"end_ms":40,"type":"session.output_audio.delta"}"#)
    scene.live.send(#"{"type":"error","event_id":"ev_err","error":{"type":"invalid_request_error","code":"unknown_parameter","message":"\#(marker)"}}"#)
    #expect(await eventually { scene.broker.current?.audio == 3 })
    #expect(await eventually { scene.log.recent.contains { $0.contains("error unknown_parameter") } })
    #expect((try? scene.broker.hangUp("s1", started.callID, device: "d1").get()) != nil)
    #expect(await eventually { scene.log.recent.contains { $0.contains("3 audio frames dropped") } })
    #expect(!scene.log.recent.contains { $0.contains(marker) })
    #expect(!scene.desk.updates.contains { "\($0.update)".contains(marker) })
    #expect(!scene.live.rawFrames.contains { $0.contains(marker) })
}

// MARK: What the reply route refused

/// The reply route recorded a reply's words before it knew whether they went, so a reply it refused (at the plan, or in
/// the send) read as sent a tick later: the voice said so, and the phone's own word that it failed was refused.
@MainActor @Test func aReplyTheMacRefusesIsNeverTakenForSent() async throws {
    for refusal in ["plan", "send"] {
        let scene = try await GrantScene()
        defer { scene.close() }
        scene.broker.sources.sent = CallBroker.sent(scene.store.remote)
        scene.store.remote.inbox.staged = []
        scene.store.remote.typer.staged = [901: .tmux]
        let callID = try await scene.started().callID
        let words = "Run the check for the \(refusal) \(UUID().uuidString.prefix(8))."
        let proposal = try #require(await scene.propose(words, id: "call_\(refusal)"))
        #expect(proposal.handsFree == true)
        if refusal == "plan" {
            scene.between.set { _ = scene.broker.stopHandsFree("s1", callID, device: "d1") }
        } else {
            scene.store.remote.typer.refusing = .held
        }
        let sent = try await scene.reply(words, naming: proposal.id, callID: callID)
        let code = GrantScene.code(sent)
        #expect(sent.status == 409 && code == (refusal == "plan" ? "gate_changed" : "cannot_deliver"), "\(refusal): \(sent.status) \(code ?? "")")
        let ticks = scene.broker.current?.ticks ?? 0
        #expect(await eventually { (scene.broker.current?.ticks ?? 0) >= ticks + 3 })
        let shown = scene.desk.proposal
        #expect(shown?.id == proposal.id && shown?.state == .proposed, "\(refusal)")
        let said = scene.spoken("was sent to the agent")
        #expect(!said, "\(refusal)")
        let failed = scene.broker.acknowledge("s1", callID, proposal.id, CallProposalAck(outcome: .failed, reason: code), device: "d1")
        #expect((try? failed.get())?.proposal?.state == .failed, "\(refusal)")
    }
}

/// A refused reply's words, recorded before the Mac knew, named the row a retry under a new key became, so the phone
/// couldn't settle the retry's bubble by its id.
@MainActor @Test func aRetryUnderANewKeyIsTheReplyItsRowNames() async throws {
    let scene = try await GrantScene(mode: .default)
    defer { scene.close() }
    scene.store.remote.inbox.staged = []
    scene.store.remote.typer.staged = [901: .tmux]
    scene.store.remote.typer.refusing = .held
    let tag = UUID().uuidString.prefix(8).lowercased()
    let words = "Run the check once more \(tag)."
    let refused = try await scene.reply(words, naming: nil, callID: "", key: "k-refused-\(tag)")
    #expect(refused.status == 409 && GrantScene.code(refused) == "cannot_deliver")
    scene.store.remote.typer.refusing = nil
    #expect(try await scene.reply(words, naming: nil, callID: "", key: "k-retry-\(tag)").status == 200)
    #expect(scene.store.remote.typer.typed.map(\.text) == [words])
    let row = TranscriptMessage(seq: 0, uuid: "u-\(tag)", role: .user, at: Date().timeIntervalSince1970 + 1, text: words)
    #expect(SentReplies.shared.annotate([row], conversation: "s1").first?.replyID == "k-retry-\(tag)")
}

/// A reply still on its way can move the turn on before the route answers: that is not a turn that moved on without it.
@MainActor @Test func aReplyStillOnItsWayIsNotStale() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    _ = try await scene.start()
    scene.live.send(LiveEvents.tell("call_w", "Tag the release"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed })
    let proposal = try #require(scene.desk.proposal)
    scene.desk.going = [("Tag the release", Date().timeIntervalSince1970)]
    scene.desk.session?.turnID = "t2"
    let ticks = scene.broker.current?.ticks ?? 0
    #expect(await eventually { (scene.broker.current?.ticks ?? 0) >= ticks + 3 })
    #expect(scene.desk.proposal?.state == .proposed)
    scene.desk.going = []
    scene.desk.reply("Tag the release", key: "k-going")
    #expect(await eventually { scene.desk.proposal?.state == .sent })
    let said = scene.spoken("moved on before it went")
    #expect(scene.desk.proposal?.id == proposal.id && !said)
}

// MARK: A call still starting

/// `current` is nil through a start's awaits, so a phone revoked, Remote turned off, the Mac going to sleep or the key
/// removed then stopped nothing: the revoked phone still got its call, with the session's title, folder and transcript in
/// the voice's instructions, until the lease lapsed. Another phone revoked leaves it be.
@MainActor @Test func whatWouldEndACallStopsOneStillStarting() async throws {
    let causes: [(name: String, ends: Bool, cause: @MainActor (CallBroker) -> Void)] = [
        ("another phone revoked", false, { $0.revoked("d9") }), ("revoked", true, { $0.revoked("d1") }),
        ("remote off", true, { $0.end(.remoteOff) }), ("sleep", true, { $0.end(.sleep) }), ("key removed", true, { $0.keyRemoved() }),
    ]
    for (name, ends, cause) in causes {
        let scene = try await CallScene(held: true)
        defer { scene.close() }
        let held = try #require(scene.held)
        held.holdAttach()
        let start = Task { await scene.broker.start("s1", CallStart(sdp: "v=0 offer"), device: "d1") }
        #expect(await eventually { held.attachesHeld == 1 }, "\(name)")
        cause(scene.broker)
        held.releaseAttach()
        let result = await start.value
        guard ends else {
            #expect((try? result.get()) != nil && scene.broker.current != nil, "\(name)")
            continue
        }
        #expect(failure(result) == .off && scene.broker.current == nil, "\(name)")
        #expect(await eventually { scene.live.hangups == ["/v1/live/sessions/live_1/hangup"] }, "\(name)")
        #expect(await eventually { !scene.live.attached }, "\(name)")
        let published = scene.desk.updates.count
        #expect(published == 0, "\(name)")
        // Nothing is left starting: the next call starts.
        #expect((try? await scene.start()) != nil, "\(name)")
    }
}

// MARK: The control socket

@MainActor private final class PingHold {
    var pings = 0
    var released = false
}

/// A ping held up on the Mac between the tick that asked for it and its going out (a main thread busy elsewhere) is timed
/// from when it goes: the time it waited is not the socket's silence, and a healthy call doesn't end as `lostMac`.
@MainActor @Test func aPingHeldUpOnTheMacIsTimedFromWhenItGoes() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    scene.broker.timing.ping = 0.2
    // Wide enough that a pong held up on a loaded machine isn't a silent socket.
    scene.broker.timing.gap = 2
    let past = Int(scene.broker.timing.gap / scene.broker.timing.tick) + 10
    let hold = PingHold()
    scene.broker.pingWaits = { [weak broker = scene.broker] in
        hold.pings += 1
        guard hold.pings == 1, let call = broker?.current else { return }
        let ticks = call.ticks
        await eventually { call.ticks >= ticks + past || call.state != .live }
        hold.released = true
    }
    _ = try await scene.start()
    let call = try #require(scene.broker.current)
    #expect(await eventually { hold.released })
    let ticks = call.ticks
    #expect(await eventually { call.ticks >= ticks + past || call.state != .live })
    #expect(call.state == .live && call.ended == nil)
}

/// Replacing the key a call runs on, from the phone or in Settings, ends the call as removing it does: the owner changed
/// the credential the call spends.
@MainActor @Test func replacingTheKeyEndsACallOnTheOldOne() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let transcription = RemoteTranscription(keychain: .inMemory())
    transcription.save("sk-test-key")
    // As CallBroker.forApp wires the app's.
    transcription.removed = { [weak broker = scene.broker] in broker?.keyRemoved() }
    scene.broker.sources.key = { [weak transcription] in transcription?.credentials()?.key }
    _ = try await scene.start()
    transcription.save(" sk-test-key ")
    #expect(scene.broker.current != nil, "the same key again changes nothing")
    transcription.save("sk-test-other")
    #expect(scene.broker.current == nil && scene.desk.updates.last?.update.ended == .keyRemoved)
    #expect(await eventually { scene.live.commands("session.close").count == 1 })
}

/// A send still out on the old control socket when the call attached again kept the pump busy, so the new socket's pump
/// went nowhere, and what was queued (here a function's result the voice waits for) sat until something else was said.
@MainActor @Test func whatWasQueuedWhenTheSocketDroppedGoesOnTheNextOne() async throws {
    let scene = try await CallScene(held: true)
    defer { scene.close() }
    _ = try await scene.start()
    let held = try #require(scene.held)
    let first = try #require(scene.broker.current?.socket)
    held.holdSends()
    scene.live.send(LiveEvents.call("call_q", "session_activity"))
    #expect(await eventually { held.sendsHeld == 1 })
    scene.live.drop()
    #expect(await eventually { scene.broker.current?.socket.map { $0 !== first } ?? false })
    held.releaseSends(failing: true)
    #expect(await eventually { scene.live.outputs("call_q").count == 1 && scene.live.commands("response.create").count == 1 })
    #expect(scene.broker.current?.state == .live)
}
