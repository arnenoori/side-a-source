import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import Testing

// The security review of the hands-free grant (2026-11-30), one test or more per finding, each against the Mac as the phone
// reaches it: the start, the voice's events on the control socket, the reply route, and the Stop hook.

// MARK: H1, N1: what a grant never lifts

@MainActor @Test func aSlashCommandOrAHiddenCharacterNeverGoesHandsFree() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try await scene.started().callID
    for (index, words) in ["/logout", "\u{200B}!rm -rf build", "\u{200B}/clear", "Run it\u{0007}"].enumerated() {
        let proposal = try #require(await scene.propose(words, id: "call_h\(index)"))
        #expect(proposal.handsFree == nil, "\(words.unicodeScalars.map(\.value))")
        // Named anyway and signed by the unlock key: the route wants Face ID, as for any reply to this session.
        let sent = try await scene.reply(proposal.text, naming: proposal.id, callID: callID)
        #expect(sent.status == 401 && GrantScene.level(sent) == "biometric", "\(words.unicodeScalars.map(\.value))")
        _ = scene.broker.acknowledge("s1", callID, proposal.id, CallProposalAck(outcome: .discarded), device: "d1")
    }
}

// MARK: M2: the caller's words, not the voice's echo, and one instruction per turn

/// The voice talks; its own words come back through the speaker and are transcribed as the caller's. They arm nothing.
/// Words that cut the voice off (it stops within a second of them) are the caller's.
@MainActor @Test func wordsHeardOverTheVoiceArmNothingUnlessTheyCutItOff() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try await scene.started().callID
    let start = scene.clock
    let voiceEnds = scene.say("It's running the tests now and they should be done in about a minute or so", at: start)
    scene.hear("running the tests now", at: start + 400)
    scene.delegate("del_echo", at: voiceEnds)
    let echoed = try #require(await scene.propose("Delete the build folder.", id: "call_e", heard: nil))
    #expect(echoed.handsFree == nil)
    _ = scene.broker.acknowledge("s1", callID, echoed.id, CallProposalAck(outcome: .discarded), device: "d1")

    let next = voiceEnds + 2_000
    let stopped = scene.say("Okay I will", at: next)
    let spoke = scene.hear("wait run the full check instead", at: stopped - 200)
    scene.delegate("del_cut", at: spoke)
    #expect(try #require(await scene.propose("Run the full check.", id: "call_c", heard: nil)).handsFree == true)
}

/// Pieces of a turn that hasn't ended arm nothing: only the turn the voice hands over (`session.delegation.created`) does.
@MainActor @Test func piecesOfATurnThatHasntEndedArmNothing() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    _ = try await scene.started()
    scene.hear("Run the full check")
    #expect(try #require(await scene.propose("Run the full check.", id: "call_1", heard: nil)).handsFree == nil)
}

/// One sentence covers one instruction, however its pieces arrive: late pieces of the ended turn, and pieces after it
/// with no turn ending, add nothing.
@MainActor @Test func oneTurnCoversOneInstructionHoweverItsWordsArrive() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try await scene.started().callID
    let end = scene.hear("Run the full check and then open a pull request")
    scene.delegate("del_1", at: end)
    let first = try #require(await scene.propose("Run the full check.", id: "call_1", heard: nil))
    #expect(first.handsFree == true)
    _ = scene.broker.acknowledge("s1", callID, first.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-1")), device: "d1")
    scene.hear("request", at: end - 200)
    scene.hear("please", at: end + 200)
    #expect(try #require(await scene.propose("Then open a pull request.", id: "call_2", heard: nil)).handsFree == nil)
}

/// The 15 seconds run on the Mac's monotonic clock, from the end of the caller's turn.
@MainActor @Test func theFifteenSecondsRunOnAClockThatOnlyGoesForward() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try await scene.started().callID
    scene.uptime = 5_000
    scene.delegate("del_1", at: scene.hear("Run the full check"))
    #expect(await eventually { scene.broker.current?.grant.armed == true })
    scene.uptime = 5_000 + LiveCallGrant.fresh + 1
    let late = try #require(await scene.propose("Run the full check.", id: "call_1", heard: nil))
    #expect(late.handsFree == nil)
    _ = scene.broker.acknowledge("s1", callID, late.id, CallProposalAck(outcome: .discarded), device: "d1")
    scene.uptime = 9_000
    scene.delegate("del_2", at: scene.hear("Run it now"))
    #expect(await eventually { scene.broker.current?.grant.armed == true })
    scene.uptime = 9_000 + LiveCallGrant.fresh - 1
    #expect(try #require(await scene.propose("Run the full check.", id: "call_2", heard: nil)).handsFree == true)
}

// MARK: M1: a follow-up queued under the grant

/// While the grant holds, the Stop hook gets what it queued; once the grant ends, the same is dropped as outranked and
/// the phone gets it back unsent.
@MainActor @Test func aFollowUpQueuedUnderTheGrantGoesOnlyWhileTheGrantHolds() async throws {
    let scene = try await GrantScene(status: "working", island: true)
    defer { scene.close() }
    let callID = try await scene.started().callID
    let first = try #require(await scene.propose("Run the full check.", id: "call_1"))
    let queued = try await scene.reply(first.text, naming: first.id, callID: callID, mode: .followUp, key: "k-1")
    #expect(queued.status == 200, "\(String(decoding: queued.body, as: UTF8.self))")
    #expect(scene.store.island.queued["s1"]?.count == 1)
    try scene.stop("s1")
    #expect(try await scene.answer("s1") == first.text)
    _ = scene.broker.acknowledge("s1", callID, first.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-1")), device: "d1")

    let second = try #require(await scene.propose("Then open a pull request.", id: "call_2"))
    #expect(try await scene.reply(second.text, naming: second.id, callID: callID, mode: .followUp, key: "k-2").status == 200)
    #expect(await scene.call("DELETE", "v1/sessions/s1/call/\(callID)/hands-free").status == 200)
    // Ending the grant leaves what it queued with what was signed: the unlock key.
    #expect(scene.store.island.queued["s1"] == [.waiting(second.text, from: .init(device: "d1", proven: .unlock))])
    try scene.stop("s1")
    #expect(await eventually { scene.store.island.queued["s1"] == nil })
    #expect(scene.store.island.droppedForPhones().contains { $0.reason == .outranked && $0.text == second.text })
}

/// The queue is written to disk with what was proven, the unlock key: back from a restart, it can't stand in for Face ID.
@MainActor @Test func aFollowUpQueuedUnderTheGrantDoesntOutliveARestart() async throws {
    let scene = try await GrantScene(status: "working", island: true)
    defer { scene.close() }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("sa-queued-\(UUID().uuidString)/queued-followups.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    scene.store.island.queuedFile = file
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    #expect(try await scene.reply(proposal.text, naming: proposal.id, callID: callID, mode: .followUp).status == 200)
    let saved = try Data(contentsOf: file)
    scene.store.island.queued = [:]
    try saved.write(to: file)
    scene.store.island.loadQueued()
    #expect(scene.store.island.queued["s1"]?.count == 1)
    try scene.stop("s1")
    #expect(await eventually { scene.store.island.queued["s1"] == nil })
    #expect(scene.store.island.droppedForPhones().contains { $0.reason == .outranked && $0.text == proposal.text })
}

// MARK: L1, L2: one proposal, one reply, word for word

@MainActor @Test func aProposalGoesOnceUnderOneKeyFromItsTurnAsProposed() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    #expect(proposal.handsFree == true && proposal.seen != nil)
    // Another turn than the one it was made in, or as a note the agent reads at its next step when it was for after the turn.
    #expect(try await scene.reply(proposal.text, naming: proposal.id, callID: callID, seen: "status working 1").status == 401)
    #expect(try await scene.reply(proposal.text, naming: proposal.id, callID: callID, mode: .note).status == 401)
    // Word for word: a space more, or the same letters written another way, is other words.
    #expect(try await scene.reply(proposal.text + " ", naming: proposal.id, callID: callID).status == 401)
    // The first key that names it takes it; another key naming it then wants Face ID.
    #expect(GrantScene.admitted(try await scene.reply(proposal.text, naming: proposal.id, callID: callID, key: "k-1")))
    let again = try await scene.reply(proposal.text, naming: proposal.id, callID: callID, key: "k-2")
    #expect(again.status == 401 && GrantScene.level(again) == "biometric")
}

@MainActor @Test func wordsMatchByTheirCodePointsNotTheirLooks() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Tell the caf\u{E9} team it shipped.", id: "call_1"))
    #expect(proposal.handsFree == true)
    let decomposed = "Tell the cafe\u{301} team it shipped."
    #expect(decomposed == proposal.text)
    #expect(try await scene.reply(decomposed, naming: proposal.id, callID: callID).status == 401)
}

// MARK: L3: checked again where it is sent

@MainActor @Test func aGrantThatEndsAfterTheSignatureCheckStopsTheReply() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    // Between the signature check and the plan: hands-free goes off and the session's row goes with it.
    scene.between.set {
        _ = scene.broker.stopHandsFree("s1", callID, device: "d1")
        scene.store.sessions.live.removeAll()
    }
    let sent = try await scene.reply(proposal.text, naming: proposal.id, callID: callID)
    #expect(GrantScene.code(sent) == ErrorCode.gateChanged.rawValue, "\(sent.status) \(String(decoding: sent.body, as: UTF8.self))")
}

// MARK: The mode leaves "runs without asking"

@MainActor @Test func aSessionThatStartsAskingEndsTheGrantForTheRestOfTheCall() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    #expect(proposal.handsFree == true)
    scene.desk.mode = .some(.default)
    #expect(await eventually { scene.desk.updates.last?.update.handsFree == nil })
    #expect(scene.broker.log.recent.contains { $0.contains("hands-free ended: the session now asks before it acts") })
    // Back to bypass: no grant comes back without a new Face ID.
    scene.desk.mode = .some(.bypassPermissions)
    let after = try await scene.reply(proposal.text, naming: proposal.id, callID: callID)
    #expect(after.status == 401)
    #expect(scene.broker.current?.grant.on == false)
}

// MARK: Second review (2026-11-30)

/// NF1: a `!` with a mark joined to it is still the agent's shell mode, in a session that asks as much as in one that
/// doesn't: Face ID, never the unlock key.
@MainActor @Test func aShellCommandWithAJoinedMarkTakesFaceIDAtTheRoute() async throws {
    let scene = try await GrantScene(mode: .default)
    defer { scene.close() }
    for text in ["!\u{301};ls", "!\u{FE0F}ls", "\n !\u{301}x"] {
        let sent = try await scene.reply(text, naming: nil, callID: "")
        #expect(sent.status == 401 && GrantScene.level(sent) == "biometric", "\(text.unicodeScalars.map(\.value))")
    }
}

/// NF2, on the owner's real call (OpenAI's delegation): the one turn it handed over arms the grant; the caller's last
/// words ("Thanks, that is all. Bye"), a minute later, arm nothing when the voice hands over on its own.
@Test func theRealCallArmsOnlyTheTurnItHandedOverWhileItsWordsWereFresh() throws {
    var grant = LiveCallGrant(on: true)
    var armed: [Bool] = []
    for line in try LiveFixture.lines("responses-delegation") {
        guard case .event(_, let event) = LiveFrames.parse(line) else { continue }
        // The recording has no arrival times: its audio clock stands in, each piece reaching the Mac as it ends.
        switch event {
        case .heard(let piece, let at, let end): grant.heard(piece, start: at, end: end, at: Double(end ?? at ?? 0) / 1_000)
        case .said(let piece, let at, let end): grant.said(piece, start: at, end: end)
        case .delegated(let delegation):
            grant.delegated(offset: delegation.offset, at: Double(delegation.offset ?? 0) / 1_000 + 0.3)
            armed.append(grant.armed)
        default: break
        }
    }
    #expect(armed == [true])
    #expect(grant.covers("Add a test for the retry limit.", mode: .bypassPermissions, at: 31))
    grant.spend()
    grant.delegated(offset: 131_000, at: 131)
    #expect(!grant.armed && !grant.covers("Delete the build folder.", mode: .bypassPermissions, at: 131))
}

/// NF3: one for after the turn never goes as a note, which reaches a running turn at its next step.
@MainActor @Test func anAfterTurnProposalNeverGoesAsANote() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    #expect(proposal.handsFree == true)
    let note = try await scene.reply(proposal.text, naming: proposal.id, callID: callID, mode: .note, submit: .queue)
    #expect(note.status == 401 && GrantScene.level(note) == "biometric")
}

/// NF3: in a running turn, one for after it goes only as a follow-up: a plain reply or a steer would reach the turn, and
/// Claude Code reads input queued in its terminal at its next step.
@MainActor @Test func anAfterTurnProposalNeverReachesARunningTurn() async throws {
    let scene = try await GrantScene(status: "working")
    defer { scene.close() }
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    #expect(proposal.handsFree == true)
    for (mode, submit) in [(ReplyMode.auto, ReplySubmit?.none), (.auto, .steer), (.auto, .queue)] {
        let sent = try await scene.reply(proposal.text, naming: proposal.id, callID: callID, mode: mode, submit: submit)
        #expect(sent.status == 401 && GrantScene.level(sent) == "biometric", "\(mode) \(String(describing: submit))")
    }
    #expect(GrantScene.admitted(try await scene.reply(proposal.text, naming: proposal.id, callID: callID, mode: .followUp)))
}

/// NF3: a turn that starts after the first look can't turn the next prompt into words for the running turn: the grant is
/// taken against the planner's own reading of the session, in the step that plans it.
@MainActor @Test func aTurnThatJustStartedCantMakeAPlainReplyASteer() async throws {
    let scene = try await GrantScene(island: true)
    defer { scene.close() }
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    scene.between.set { try? scene.status("working") }
    let sent = try await scene.reply(proposal.text, naming: proposal.id, callID: callID)
    #expect(GrantScene.code(sent) == ErrorCode.gateChanged.rawValue, "\(sent.status) \(String(decoding: sent.body, as: UTF8.self))")
}

/// NF5: every time the Mac reads the session's mode under the grant (a proposal, a reply naming the call, a tick) and it
/// isn't one that runs without asking, the grant ends: a change shorter than a tick still ends it.
@MainActor @Test func aModeTheMacReadsBetweenTicksEndsTheGrant() async throws {
    for read in ["proposal", "reply"] {
        let scene = try await GrantScene()
        scene.broker.timing.tick = 3_600
        let callID = try await scene.started().callID
        let first = try #require(await scene.propose("Run the full check.", id: "call_1"))
        #expect(first.handsFree == true)
        scene.desk.mode = .some(.default)
        if read == "proposal" {
            _ = scene.broker.acknowledge("s1", callID, first.id, CallProposalAck(outcome: .discarded), device: "d1")
            let second = try #require(await scene.propose("Open a pull request.", id: "call_2"))
            #expect(second.handsFree == nil)
            _ = scene.broker.acknowledge("s1", callID, second.id, CallProposalAck(outcome: .discarded), device: "d1")
        } else {
            _ = try await scene.reply(first.text, naming: first.id, callID: callID)
            _ = scene.broker.acknowledge("s1", callID, first.id, CallProposalAck(outcome: .discarded), device: "d1")
        }
        scene.desk.mode = .some(.bypassPermissions)
        #expect(scene.broker.current?.grant.on == false, "\(read)")
        #expect(scene.desk.updates.last?.update.handsFree == nil, "\(read)")
        #expect(try #require(await scene.propose("Then push it.", id: "call_3")).handsFree == nil, "\(read)")
        scene.close()
    }
}

/// NF5: a session the Mac can no longer find ends the grant too.
@MainActor @Test func aSessionThatGoesAwayEndsTheGrant() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    _ = try await scene.started()
    scene.desk.mode = PermissionMode??.none
    #expect(await eventually { scene.broker.current?.grant.on == false })
    #expect(scene.broker.log.recent.contains { $0.contains("hands-free ended: the session can't be found") }, "\(scene.broker.log.recent)")
    #expect(scene.broker.current?.state == .live)
}

/// Through the real server and its idempotency layer: a retry under the same key is answered from the first, which took
/// the proposal; another key naming it then wants Face ID.
@MainActor @Test func aRetryUnderTheSameKeyIsAnsweredOnceThroughTheServer() async throws {
    let scene = try await GrantScene(status: "working", island: true)
    defer { scene.close() }
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let server = RemoteServer(identity: identity, epoch: "e1", handler: RemoteRoutes.handler(scene.store.remote))
    let token = DeviceToken.make()
    server.setDevices([(id: "d1", hash: DeviceToken.hash(token))])
    let port = freePort()
    server.serve(addresses: ["127.0.0.1"], port: port)
    defer { server.stop() }
    #expect(await eventually { server.listenerStates.values.first == .ready })
    let transport = URLSessionTransport(trust: PinnedTrust(.pinned(identity.spkiHash.base64URL)))
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    func post(_ signed: (body: Data, confirm: String), key: String) async throws -> HTTPURLResponse {
        var request = URLRequest(url: try #require(URL(string: "https://127.0.0.1:\(port)/v1/sessions/s1/reply")))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(key, forHTTPHeaderField: "Idempotency-Key")
        request.setValue(signed.confirm, forHTTPHeaderField: ConfirmSignature.header)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = signed.body
        return try await transport.send(request).1
    }
    let signed = try scene.signedReply(proposal.text, naming: proposal.id, callID: callID, mode: .followUp)
    let first = try await post(signed, key: "k-1")
    #expect(first.statusCode == 200 && first.value(forHTTPHeaderField: "Idempotent-Replay") == nil)
    let retry = try await post(signed, key: "k-1")
    #expect(retry.statusCode == 200 && retry.value(forHTTPHeaderField: "Idempotent-Replay") == "true")
    #expect(scene.store.island.queued["s1"]?.count == 1)
    let other = try await post(try scene.signedReply(proposal.text, naming: proposal.id, callID: callID, mode: .followUp), key: "k-2")
    #expect(other.statusCode == 401)
    #expect(scene.store.island.queued["s1"]?.count == 1)
}

/// L3, at the send: the grant ends after the reply was planned and before it is typed, and the send stops it.
@MainActor @Test func aGrantThatEndsBetweenThePlanAndTheSendStopsIt() async throws {
    let scene = try await GrantScene(hosted: "sa-handsfree-\(UUID().uuidString.prefix(8).lowercased())")
    defer { scene.close() }
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    var planned = false
    scene.broker.grantedReplyPlanned = {
        planned = true
        _ = scene.broker.stopHandsFree("s1", callID, device: "d1")
    }
    let sent = try await scene.reply(proposal.text, naming: proposal.id, callID: callID)
    #expect(planned)
    #expect(GrantScene.code(sent) == ErrorCode.gateChanged.rawValue, "\(sent.status) \(String(decoding: sent.body, as: UTF8.self))")
}

/// A7: the voice takes the instruction back after the reply took the grant and before it is typed: nothing is typed,
/// as the voice has already said.
@MainActor @Test func anInstructionTakenBackBetweenThePlanAndTheSendIsNotSent() async throws {
    let scene = try await GrantScene(hosted: "sa-handsfree-\(UUID().uuidString.prefix(8).lowercased())")
    defer { scene.close() }
    let callID = try await scene.started().callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    var withdrawn = false
    scene.broker.grantedReplyPlanned = {
        if case .withdrawn = scene.broker.current?.proposals.withdraw() { withdrawn = true }
    }
    let sent = try await scene.reply(proposal.text, naming: proposal.id, callID: callID)
    #expect(withdrawn)
    #expect(GrantScene.code(sent) == ErrorCode.gateChanged.rawValue, "\(sent.status) \(String(decoding: sent.body, as: UTF8.self))")
}
