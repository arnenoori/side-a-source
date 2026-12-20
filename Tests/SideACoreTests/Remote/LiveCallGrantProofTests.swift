import SideACore
import SideAProtocol
import Testing

@Test func grantAuthorityRequiresFreshUnspentCallerSpeech() {
    for mask in 0..<16 {
        var grant = LiveCallGrant(on: true)
        let echo = mask & 1 != 0, spend = mask & 2 != 0, revoke = mask & 4 != 0, late = mask & 8 != 0
        if echo { grant.said("voice", start: 0, end: 1500) }
        if !late { grant.heard("caller", start: 100, end: 200, at: 100) }
        #expect(!grant.covers("Check the result", mode: .bypassPermissions, at: 100))
        grant.delegated(offset: 1500, at: 100)
        if late { grant.heard("caller", start: 100, end: 200, at: 100) }
        if spend { grant.spend() }
        if revoke { grant.end() }
        for age in [-1.0, 0, 14, 15, 15.01] {
            for mode: PermissionMode? in PermissionMode.withoutAsking.map(Optional.some) + [.default, .plan, .acceptEdits, nil, .init(rawValue: "unknown")] {
                let allowed = mode.map(PermissionMode.withoutAsking.contains) == true
                let expected = !echo && !spend && !revoke && allowed && (0...15).contains(age)
                #expect(grant.covers("Check the result", mode: mode, at: 100 + age) == expected, "mask \(mask), age \(age), mode \(String(describing: mode))")
                for text in ["!command", "/logout", " /permissions", "\u{200B}/clear", "Check\u{0007}"] {
                    #expect(!grant.covers(text, mode: mode, at: 100 + age))
                }
            }
        }
        grant.heard("replayed", start: 1500, end: 1600, at: 101)
        grant.delegated(offset: 1500, at: 101)
        if spend { #expect(!grant.covers("Check the result", mode: .auto, at: 101)) }
        grant.heard("next turn", start: 1700, end: 1900, at: 102)
        grant.delegated(offset: 1900, at: 102)
        #expect(grant.covers("Check the result", mode: .bypassPermissions, at: 102) == !revoke)
    }
}

@Test func proposalFallbackCannotRegainHandsFreeAndReceiptsStayBound() throws {
    for revoked in [false, true] {
        var proposals = LiveCallProposals(callID: "call", sessionID: "session")
        let first = try proposals.propose(id: "p1", asker: "caller", text: "Check the result", delivery: .now,
                                          turnID: "t1", seen: "mark", confirm: true, handsFree: true, at: 100).get()
        #expect(first.wire.handsFree == true && !first.confirm)
        #expect(throws: LiveCallProposals.Refusal.gone) { try proposals.acknowledge("other", .sent, key: "r1").get() }
        if revoked {
            #expect(proposals.confirmEach()?.confirm == true)
        } else {
            let fallback = try proposals.acknowledge("p1", .failed, reason: LiveCallProposals.confirmRequired).get()
            #expect(fallback.confirm && !fallback.handsFree)
        }
        #expect(proposals.pending?.wire.handsFree == nil && proposals.confirmEach() == nil)
        let sent = try proposals.acknowledge("p1", .sent, key: "r1").get()
        let retry = try proposals.acknowledge("p1", .sent, key: "r1").get()
        #expect(sent == retry && proposals.pending == nil)
        #expect(proposals.receipt(.read, key: "other") == nil)
        #expect(proposals.receipt(.read, key: "r1")?.state == .read)
        #expect(proposals.receipt(.held, key: "r1") == nil)
    }
}

@Test func callerPiecesMustBelongToTheTurnAndCannotBeSpeakerEcho() {
    // Caller audio spans 100–400. The hand-over ends the turn at 1500.
    for (voice, heardAt, expected) in [
        ([(0, 1100)], 100.0, true), ([(0, 1101)], 100, false),
        ([(0, 200), (500, 600)], 100, false), ([(1600, 1700)], 100, true),
        ([], 84, false), ([], 85, true),
    ] {
        var grant = LiveCallGrant(on: true)
        for (start, end) in voice { grant.said("voice", start: start, end: end) }
        grant.heard("caller", start: 100, end: 400, at: heardAt)
        grant.delegated(offset: 1500, at: 100)
        #expect(grant.covers("Check the result", mode: .bypassPermissions, at: 100) == expected, "\(voice), \(heardAt)")
        grant.spend()
        grant.delegated(offset: 3000, at: 101)
        grant.heard("stale", start: 100, end: 200, at: 101)
        grant.heard(" ", start: 2000, end: 2100, at: 101)
        grant.heard("no offset", start: nil, end: nil, at: 101)
        #expect(!grant.armed)
    }
}
