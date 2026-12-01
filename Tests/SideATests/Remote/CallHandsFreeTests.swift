import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

// A call's hands-free grant end to end on the Mac (GrantScene): the start, what the broker proposes, the reply route.

@MainActor @Test func theGrantTakesFaceIDOverItsOwnSubjectAndOnlyWhereItHelps() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    #expect(scene.store.remote.capabilities.isSuperset(of: [.call, .callHandsFree]))
    // The unlock key can't grant it, nor can Face ID over a plain start's subject.
    let unlocked = try await scene.start(handsFree: true, signer: .unlock)
    #expect(GrantScene.code(unlocked) == "confirm_required" && GrantScene.level(unlocked) == "biometric")
    #expect(GrantScene.code(try await scene.start(handsFree: true, plainSubject: true)) == "confirm_invalid")
    #expect(scene.live.created.isEmpty)

    let started = try await scene.start(handsFree: true)
    #expect(started.status == 201)
    let answer = try JSONDecoder().decode(CallStarted.self, from: started.body)
    #expect(answer.handsFree == true)
    let read = try JSONDecoder().decode(CallUpdate.self, from: (await scene.call("GET", "v1/sessions/s1/call")).body)
    #expect(read.handsFree == true && scene.desk.updates.first?.update.handsFree == true)
    #expect(scene.broker.log.recent.contains { $0.contains("hands-free") })
}

@MainActor @Test func aSessionThatAsksOrCantBeReadTakesNoGrant() async throws {
    for mode: PermissionMode? in [.default, nil] {
        let scene = try await GrantScene(mode: mode)
        let started = try await scene.start(handsFree: true)
        #expect(started.status == 201)
        #expect(try JSONDecoder().decode(CallStarted.self, from: started.body).handsFree == nil, "\(String(describing: mode))")
        #expect(scene.desk.updates.last?.update.handsFree == nil)
        scene.close()
    }
}

@MainActor @Test func theReplyRouteLiftsFaceIDOnlyForTheHandsFreeProposalWaitingOnThisCall() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let answer = try JSONDecoder().decode(CallStarted.self, from: try await scene.start(handsFree: true).body)
    let callID = answer.callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    #expect(proposal.handsFree == true)
    #expect(await eventually { scene.live.outputs("call_1").first?.contains(#""status":"sending""#) == true })

    // Not naming it, naming another, other words, another call, another phone: Face ID, as without a grant.
    let bare = try await scene.reply(proposal.text, naming: nil, callID: callID)
    #expect(bare.status == 401 && GrantScene.level(bare) == "biometric")
    #expect(try await scene.reply(proposal.text, naming: "p-other", callID: callID).status == 401)
    #expect(try await scene.reply("Run the full check, then push to main.", naming: proposal.id, callID: callID).status == 401)
    #expect(try await scene.reply(proposal.text, naming: proposal.id, callID: "call_other").status == 401)
    #expect(try await scene.reply(proposal.text, naming: proposal.id, callID: callID, device: "d2").status == 401)

    // The proposal itself, signed by the unlock key: through.
    let sent = try await scene.reply(proposal.text, naming: proposal.id, callID: callID)
    #expect(GrantScene.admitted(sent), "\(sent.status) \(String(decoding: sent.body, as: UTF8.self))")
}

@MainActor @Test func eachHandsFreeInstructionNeedsSomethingTheCallerJustSaid() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try JSONDecoder().decode(CallStarted.self, from: try await scene.start(handsFree: true).body).callID
    // Nothing said yet: the voice can't send into a silence.
    let unasked = try #require(await scene.propose("Delete the build folder.", id: "call_0", heard: nil))
    #expect(unasked.handsFree == nil)
    #expect(await eventually { scene.live.outputs("call_0").first?.contains("needs_confirm") == true })
    #expect(try await scene.reply(unasked.text, naming: unasked.id, callID: callID).status == 401)
    #expect(await eventually { scene.broker.log.recent.contains { $0.contains("for Face ID: no fresh turn of the caller's own to send it on") } })
    _ = scene.broker.acknowledge("s1", callID, unasked.id, CallProposalAck(outcome: .discarded), device: "d1")

    let first = try #require(await scene.propose("Run the full check.", id: "call_1"))
    #expect(first.handsFree == true)
    scene.desk.reply(first.text, key: "k-1")
    _ = scene.broker.acknowledge("s1", callID, first.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-1")), device: "d1")
    // The voice chaining a second off the same words: it waits for Face ID.
    let chained = try #require(await scene.propose("Then push to main.", id: "call_2", heard: nil))
    #expect(chained.handsFree == nil)
    _ = scene.broker.acknowledge("s1", callID, chained.id, CallProposalAck(outcome: .discarded), device: "d1")
    // A shell command takes Face ID whatever was said.
    let shell = try #require(await scene.propose("!rm -rf build", id: "call_3"))
    #expect(shell.handsFree == nil)
    #expect(await eventually { scene.broker.log.recent.contains { $0.contains("for Face ID: not something the grant covers") } })
    _ = scene.broker.acknowledge("s1", callID, shell.id, CallProposalAck(outcome: .discarded), device: "d1")
    // Said again, the next goes.
    #expect(try #require(await scene.propose("Then open a pull request.", id: "call_4")).handsFree == true)
}

@MainActor @Test func turningItOffEndsItAtTheMacAndWhatWaitsAsksForFaceID() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let callID = try JSONDecoder().decode(CallStarted.self, from: try await scene.start(handsFree: true).body).callID
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    #expect(proposal.handsFree == true)
    #expect(GrantScene.code(await scene.call("DELETE", "v1/sessions/s1/call/\(callID)/hands-free", device: "d2")) == "call_not_owner")
    let off = await scene.call("DELETE", "v1/sessions/s1/call/\(callID)/hands-free")
    #expect(off.status == 200)
    let update = try JSONDecoder().decode(CallUpdate.self, from: off.body)
    #expect(update.handsFree == nil && update.proposal?.id == proposal.id && update.proposal?.handsFree == nil && update.proposal?.state == .proposed)
    #expect(await eventually { scene.spoken("needs the user to confirm it on their phone") })
    // What the phone had in flight is now refused for Face ID, and so is everything after.
    #expect(try await scene.reply(proposal.text, naming: proposal.id, callID: callID).status == 401)
    // Again changes nothing.
    #expect(await scene.call("DELETE", "v1/sessions/s1/call/\(callID)/hands-free").status == 200)
}

@MainActor @Test func theGrantEndsWithTheCallAndWhenTheModeCantBeRead() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    let first = try JSONDecoder().decode(CallStarted.self, from: try await scene.start(handsFree: true).body)
    let proposal = try #require(await scene.propose("Run the full check.", id: "call_1"))
    scene.desk.mode = .some(nil)
    #expect(await eventually { scene.desk.updates.last?.update.handsFree == nil })
    #expect(scene.desk.updates.last?.update.proposal?.handsFree == nil)
    #expect(scene.broker.log.recent.contains { $0.contains("hands-free ended: the session's mode can't be read") })
    // Readable again, it stays ended: a grant is never given back without a new Face ID.
    scene.desk.mode = .some(.bypassPermissions)
    #expect(try await scene.reply(proposal.text, naming: proposal.id, callID: first.callID).status == 401)
    #expect(await scene.call("DELETE", "v1/sessions/s1/call/\(first.callID)").status == 204)

    // A new call without a grant on the same session: the old call's proposal is nothing to it.
    let second = try JSONDecoder().decode(CallStarted.self, from: try await scene.start(handsFree: false, offer: "v=0 second").body)
    #expect(second.handsFree == nil)
    let plain = try #require(await scene.propose("Run the full check.", id: "call_9"))
    #expect(plain.handsFree == nil)
    #expect(try await scene.reply(proposal.text, naming: proposal.id, callID: first.callID).status == 401)
    #expect(try await scene.reply(plain.text, naming: plain.id, callID: second.callID).status == 401)
    // Without the grant, the reply is what it always was: Face ID for a session that runs without asking.
    #expect(GrantScene.admitted(try await scene.reply(plain.text, naming: nil, callID: second.callID, signer: .confirm)))
}
