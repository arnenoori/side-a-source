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

    init(claude: (any CallDelegate)? = nil) async throws {
        live = try FakeLive()
        desk.claude = claude
        guard let defaults = UserDefaults(suiteName: suite) else { throw NoDefaults() }
        let base = try await live.base()
        let desk = desk
        broker = CallBroker(defaults: defaults, sources: desk.sources, transport: OpenAILive(base: base, session: URLSession(configuration: .ephemeral)),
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
