import Foundation
@testable import SideACore
import SideAProtocol
import Testing

/// A call's hands-free grant covers a proposal only in a session that runs without asking, for words the grant may
/// lift, and only on a turn of the caller's own that ended in the last 15 seconds and no earlier proposal went on.
@Test func theGrantCoversAFreshTurnOnceAndOnlyWhatItMayLift() {
    var grant = LiveCallGrant(on: true)
    let words = "Run the full check."
    #expect(!grant.covers(words, mode: .bypassPermissions, at: 100), "nothing heard yet: the voice can't send into a silence")
    grant.heard("   ", start: 600, end: 800, at: 100)
    grant.delegated(offset: 800, at: 100)
    #expect(!grant.covers(words, mode: .bypassPermissions, at: 100), "an empty piece isn't speech")
    grant.heard(" tell it to run", start: 1_000, end: 1_200, at: 100)
    grant.heard(" the full check", start: 1_200, end: 1_400, at: 100)
    #expect(!grant.covers(words, mode: .bypassPermissions, at: 100), "the caller hasn't finished")
    grant.delegated(offset: 1_400, at: 100)
    for mode in PermissionMode.withoutAsking { #expect(grant.covers(words, mode: mode, at: 101), "\(mode.rawValue)") }
    // Where the grant lifts nothing, it covers nothing: a mode that asks needs no Face ID, and an unknown one keeps it.
    for mode: PermissionMode? in [.default, .plan, .acceptEdits, nil, PermissionMode(rawValue: "yolo")] {
        #expect(!grant.covers(words, mode: mode, at: 101), "\(String(describing: mode))")
    }
    for command in ["!git push --force", "/logout", " /permissions", "\u{200B}/clear", "Run it\u{0007}"] {
        #expect(!grant.covers(command, mode: .bypassPermissions, at: 101), "\(command.unicodeScalars.map(\.value)) takes Face ID under any grant")
    }
    #expect(!grant.covers(words, mode: .bypassPermissions, at: 100 + LiveCallGrant.fresh + 0.1), "too long since the caller's turn ended")
    #expect(grant.covers(words, mode: .bypassPermissions, at: 100 + LiveCallGrant.fresh))
    #expect(!grant.covers(words, mode: .bypassPermissions, at: 99), "a clock that went back")

    // One turn, one hands-free proposal: the next needs the caller to finish another.
    grant.spend()
    #expect(!grant.covers("Then open a pull request.", mode: .bypassPermissions, at: 102))
    grant.heard(" check", start: 1_400, end: 1_600, at: 102)
    #expect(!grant.covers("Then open a pull request.", mode: .bypassPermissions, at: 102), "a late piece of the turn that was spent")
    grant.heard(" and then open a pull request", start: 1_800, end: 2_400, at: 102)
    #expect(!grant.covers("Then open a pull request.", mode: .bypassPermissions, at: 103), "words after it, with no turn ending")
    grant.delegated(offset: 1_400, at: 103)
    #expect(!grant.covers("Then open a pull request.", mode: .bypassPermissions, at: 103), "the voice handing over again isn't the caller")
    grant.delegated(offset: 2_400, at: 104)
    #expect(grant.covers("Then open a pull request.", mode: .bypassPermissions, at: 104))

    grant.end()
    #expect(!grant.on && !grant.covers("Then open a pull request.", mode: .bypassPermissions, at: 104))
    #expect(!LiveCallGrant().covers(words, mode: .bypassPermissions, at: 1), "a call without a grant")
}

/// The voice's own words, coming back through the speaker or a TV while it speaks, are transcribed as the caller's. Taken
/// for the caller's only when the voice stops within a second: they cut it off.
@Test func theVoicesOwnWordsComingBackArmNothing() {
    var grant = LiveCallGrant(on: true)
    for at in stride(from: 3_000, to: 6_000, by: 200) { grant.said(" word", start: at, end: at + 200) }
    grant.heard(" running the tests", start: 3_400, end: 3_800, at: 10)
    grant.delegated(offset: 6_000, at: 10)
    #expect(!grant.armed && !grant.covers("Delete the build folder.", mode: .bypassPermissions, at: 11))

    // Overlapping its last words, and it stopped: the caller cut in.
    for at in stride(from: 8_000, to: 8_600, by: 200) { grant.said(" okay", start: at, end: at + 200) }
    grant.heard(" wait, run the full check", start: 8_400, end: 9_400, at: 12)
    grant.delegated(offset: 9_400, at: 12)
    #expect(grant.covers("Run the full check.", mode: .bypassPermissions, at: 13))
    grant.spend()

    // A pause doesn't make it the caller's: the voice went on before the caller's turn ended.
    for at in [12_000, 12_200, 13_200, 13_400] { grant.said(" so", start: at, end: at + 200) }
    grant.heard(" and push it", start: 12_100, end: 12_400, at: 14)
    grant.delegated(offset: 13_600, at: 14)
    #expect(!grant.armed)
    // What the voice says once the caller's turn has ended is its answer, not it going on.
    for at in [14_800, 15_000] { grant.said(" and", start: at, end: at + 200) }
    grant.heard(" push it", start: 15_000, end: 15_400, at: 15)
    for at in stride(from: 15_600, to: 16_400, by: 200) { grant.said(" sure", start: at, end: at + 200) }
    grant.delegated(offset: 15_400, at: 15)
    #expect(grant.covers("Push it.", mode: .bypassPermissions, at: 15))
}

/// The turn's end can come before its words are transcribed: they still belong to that turn, and arm it when they come.
@Test func wordsTranscribedAfterTheTurnEndedBelongToIt() {
    var grant = LiveCallGrant(on: true)
    grant.delegated(offset: 2_000, at: 50)
    #expect(!grant.armed)
    grant.heard(" run the full check", start: 1_200, end: 2_000, at: 50)
    #expect(grant.covers("Run the full check.", mode: .bypassPermissions, at: 51))
    grant.spend()
    // A piece from before that turn can't arm a later one: it belongs to a turn already weighed.
    grant.delegated(offset: 4_000, at: 52)
    grant.heard(" stale", start: 900, end: 1_100, at: 52)
    grant.heard(" ", start: 3_000, end: 3_200, at: 52)
    #expect(!grant.armed)
    // No place on the audio clock: nothing to weigh it by.
    grant.heard(" push it", start: nil, end: nil, at: 53)
    grant.delegated(offset: nil, at: 53)
    #expect(!grant.armed)
}

/// Words count only while fresh: ones that reached the Mac a minute before the voice handed over arm nothing, and the
/// 15 seconds run from the newest of the caller's words, not from the hand-over.
@Test func wordsOfAnyAgeDontArmALaterHandOver() {
    var grant = LiveCallGrant(on: true)
    grant.heard(" thanks", start: 1_000, end: 1_400, at: 0)
    grant.delegated(offset: 61_000, at: 60)
    #expect(!grant.armed && !grant.covers("Run the full check.", mode: .bypassPermissions, at: 60))

    grant.heard(" run the full check", start: 70_000, end: 71_000, at: 100)
    grant.delegated(offset: 71_000, at: 110)
    #expect(grant.covers("Run the full check.", mode: .bypassPermissions, at: 115))
    #expect(!grant.covers("Run the full check.", mode: .bypassPermissions, at: 115.5), "words more than 15 seconds old")
}

/// The voice answered them itself, with no hand-over: a later hand-over, however soon, isn't about them.
@Test func wordsTheVoiceAlreadyAnsweredArmNothing() {
    var grant = LiveCallGrant(on: true)
    grant.heard(" thanks, that is all", start: 68_400, end: 69_400, at: 69)
    grant.said(" Bye!", start: 69_800, end: 70_000)
    grant.delegated(offset: 72_000, at: 72)
    #expect(!grant.armed)
    // The voice's acknowledgement can start after the turn ends and still arrive before the hand-over: not an answer.
    grant.heard(" tell it to add a test", start: 74_000, end: 75_000, at: 75)
    grant.said(" Sure!", start: 75_200, end: 75_400)
    grant.delegated(offset: 75_000, at: 75.5)
    #expect(grant.covers("Add a test.", mode: .bypassPermissions, at: 76))
}

@Test func aHandsFreeProposalSaysSoAndFallsBackToFaceIDWhenAsked() throws {
    var book = LiveCallProposals(callID: "c1", sessionID: "s1")
    let free = try book.propose(id: "p1", asker: "d1", text: " Run the full check. ", delivery: .afterTurn, turnID: "t1", seen: "t1", confirm: true,
                                handsFree: true, at: 1).get()
    #expect(free.handsFree && !free.confirm && free.wire.handsFree == true)
    #expect(free.started.spoken.contains("Sending this to the agent now"))
    // The reply route wanted Face ID after all: it waits on the phone, no longer hands-free.
    let held = try book.acknowledge("p1", .failed, reason: LiveCallProposals.confirmRequired).get()
    #expect(held.confirm && !held.handsFree && held.wire.handsFree == nil && held.state == .proposed)
    #expect(book.confirmEach() == nil, "nothing hands-free left to turn back")
    _ = book.acknowledge("p1", .discarded)

    // The grant ending with one still with the phone turns it back to waiting for Face ID.
    _ = try book.propose(id: "p2", asker: "d2", text: "Then open a pull request.", delivery: .afterTurn, turnID: "t1", seen: "t1", confirm: true,
                         handsFree: true, at: 2).get()
    let confirmed = book.confirmEach()
    let turned = try #require(confirmed)
    #expect(turned.id == "p2" && turned.confirm && !turned.handsFree && book.pending?.wire.handsFree == nil)
    #expect(turned.started.spoken.contains("needs the user to confirm it on their phone"))

    // Without a grant nothing is hands-free, as before.
    var plain = LiveCallProposals(callID: "c2", sessionID: "s1")
    let asked = try plain.propose(id: "p3", asker: "d3", text: "Deploy", delivery: .now, turnID: nil, seen: nil, confirm: true, at: 3).get()
    #expect(asked.confirm && !asked.handsFree && asked.wire.handsFree == nil)
}
