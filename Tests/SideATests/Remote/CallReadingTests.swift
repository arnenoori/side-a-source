import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// One reading of the list without the session (Claude Code caught writing its registry file) is not the session
/// ending: only two ticks in a row end the call, and a session that comes back within the grace keeps it.
@MainActor @Test func oneReadingWithoutTheSessionDoesNotEndTheCall() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    scene.broker.timing.tick = 3_600
    _ = try await scene.start()
    let call = try #require(scene.broker.current)
    let session = scene.desk.session
    await scene.broker.observe(call, Date())
    scene.desk.session = nil
    await scene.broker.observe(call, Date())
    #expect(call.endAt == nil)
    scene.desk.session = session
    await scene.broker.observe(call, Date())
    scene.desk.session = nil
    await scene.broker.observe(call, Date())
    #expect(call.endAt == nil)
    await scene.broker.observe(call, Date())
    #expect(call.endAt != nil)
    #expect(await eventually { scene.spoken("The session has ended") })

    scene.desk.session = session
    await scene.broker.observe(call, Date())
    #expect(call.endAt == nil && scene.broker.current?.state == .live)
    #expect(await eventually { scene.spoken("running again") })
}

/// The same for the hands-free grant: a session not found on one tick doesn't hold it, and doesn't end it either.
@MainActor @Test func oneReadingWithoutTheSessionKeepsTheGrant() async throws {
    let scene = try await GrantScene()
    defer { scene.close() }
    scene.broker.timing.tick = 3_600
    _ = try await scene.started()
    let call = try #require(scene.broker.current)
    scene.desk.mode = PermissionMode??.none
    await scene.broker.observe(call, Date())
    #expect(call.grant.on)
    scene.desk.mode = .some(.bypassPermissions)
    await scene.broker.observe(call, Date())
    scene.desk.mode = PermissionMode??.none
    await scene.broker.observe(call, Date())
    #expect(call.grant.on)
    await scene.broker.observe(call, Date())
    #expect(!call.grant.on)
    #expect(scene.broker.log.recent.contains { $0.contains("hands-free ended: the session can't be found") })
}

/// The reply route's record said the instruction went; the phone's word that came after says it waits for the turn to
/// end. The voice is told that, not left believing it was sent.
@MainActor @Test func aLateWordThatTheInstructionIsQueuedIsHeard() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let started = try await scene.start()
    scene.live.send(LiveEvents.tell("call_q", "Commit it"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed })
    let proposal = try #require(scene.desk.proposal)
    scene.desk.reply("Commit it", key: "k-queued")
    #expect(await eventually { scene.desk.proposal?.state == .sent })
    let update = try scene.ack(started, proposal.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-queued", delivery: .queued))).get()
    #expect(update.proposal?.state == .queued && update.proposal?.id == proposal.id)
    #expect(await eventually { scene.spoken("The instruction is queued") })
    // Said again, nothing more is said.
    #expect(try scene.ack(started, proposal.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-queued", delivery: .queued))).get().proposal?.state == .queued)
}
