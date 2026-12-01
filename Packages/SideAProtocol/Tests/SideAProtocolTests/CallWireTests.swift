import Foundation
import SideAProtocol
import SideAProtocolFixtures
import Testing

private func roundTrips<T: Codable & Equatable>(_ value: T) throws -> T {
    try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value))
}

private func object(_ value: some Encodable) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(value)) as? [String: Any])
}

@Test func everyCallBodySurvivesTheWire() throws {
    let proposal = CallProposal(id: "p1", text: "Run the tests again", delivery: .afterTurn, turnID: "t7", seen: "t7")
    let values: [any Codable & Equatable] = [
        CallStart(sdp: "v=0\r\n"), CallStart(sdp: "v=0\r\n", voice: "marin"),
        CallStarted(callID: "c1", sdp: "answer", leaseSeconds: 30), CallStarted(callID: "c1", sdp: "answer", leaseSeconds: 30, maxSeconds: 1200),
        CallLease(leaseSeconds: 30, state: .live),
        proposal, CallProposal(id: "p2", text: "x", delivery: .now, state: .failed, reason: "The session moved on."),
        CallUpdate(callID: "c1", sessionID: "s1", state: .live), CallUpdate(callID: "c1", sessionID: "s1", state: .live, proposal: proposal),
        CallUpdate(callID: "c1", sessionID: "s1", state: .ended, ended: .leaseLapsed),
        CallProposalAck(outcome: .sent, item: CallSentItem(key: "k1", delivery: .queued)), CallProposalAck(outcome: .discarded),
        CallProposalAck(outcome: .failed, reason: "session_moved_on"),
    ]
    for value in values {
        func check<T: Codable & Equatable>(_ value: T) throws { #expect(try roundTrips(value) == value, "\(T.self)") }
        try check(value)
    }
}

@Test func emptyCallFieldsAreLeftOutNotNull() throws {
    #expect(try object(CallStart(sdp: "o")).keys.sorted() == ["sdp"])
    #expect(try object(CallStarted(callID: "c", sdp: "a", leaseSeconds: 30)).keys.sorted() == ["callID", "leaseSeconds", "sdp"])
    #expect(try object(CallUpdate(callID: "c", sessionID: "s", state: .live)).keys.sorted() == ["callID", "sessionID", "state"])
    #expect(try object(CallProposal(id: "p", text: "t", delivery: .now)).keys.sorted() == ["delivery", "id", "state", "text"])
    #expect(try object(CallProposalAck(outcome: .discarded)).keys.sorted() == ["outcome"])
}

@Test func callStatesAndReasonsAreOpenStrings() throws {
    let update = try JSONDecoder().decode(CallUpdate.self, from: Data(#"""
        {"callID":"c","sessionID":"s","state":"ringing","ended":"meteor","proposal":{"id":"p","text":"t","delivery":"later","state":"pondered"}}
        """#.utf8))
    #expect(update.state.rawValue == "ringing" && update.ended?.rawValue == "meteor")
    #expect(update.proposal?.delivery.rawValue == "later" && update.proposal?.state.rawValue == "pondered")
    let ack = try JSONDecoder().decode(CallProposalAck.self, from: Data(#"{"outcome":"shrugged"}"#.utf8))
    #expect(ack.outcome.rawValue == "shrugged")
}

@Test func aCallUpdateTravelsAsItsOwnEventAndOldPhonesSeeAnUnknownOne() throws {
    let update = CallUpdate(callID: "c1", sessionID: "s1", state: .live, proposal: CallProposal(id: "p1", text: "hi", delivery: .now))
    let frame = try JSONEncoder().encode(CallUpdateFrame(at: 1_700_000_000, update: update))
    #expect(CallUpdateFrame(frame: frame)?.data == update)
    let envelope = try JSONDecoder().decode(EventEnvelope.self, from: frame)
    #expect(envelope.event == .unknown(type: "call.update") && envelope.seq == nil)
    let other = try JSONEncoder().encode(EventEnvelope(at: 1, event: .bye(reason: "sleep")))
    #expect(CallUpdateFrame(frame: other) == nil)
}

@Test func theCallSignatureCoversTheSessionAndTheExactOffer() throws {
    let subject = try ConfirmMessage.subject(callSession: "s1", offer: "v=0\r\na=group:BUNDLE 0\r\n")
    #expect(subject.hasPrefix("s1:") && subject.count == "s1:".count + 43)
    #expect(try ConfirmMessage.subject(callSession: "s1", offer: "v=0\r\na=group:BUNDLE 1\r\n") != subject)
    #expect(try ConfirmMessage.subject(callSession: "s2", offer: "v=0\r\na=group:BUNDLE 0\r\n") != subject)
    #expect(throws: ConfirmMessage.Invalid.separator("sessionID")) { try ConfirmMessage.subject(callSession: "a:b", offer: "o") }
    #expect(ConfirmPurpose.call.rawValue == "call" && Capability.call.rawValue == "call")
}

@Test func callRoutesNameTheSessionAndTheCall() {
    #expect(CallRoute.call("s1") == "/v1/sessions/s1/call")
    #expect(CallRoute.lease("s1", "c1") == "/v1/sessions/s1/call/c1/lease")
    #expect(CallRoute.end("s1", "c1") == "/v1/sessions/s1/call/c1")
    #expect(CallRoute.proposal("s1", "c1", "p1") == "/v1/sessions/s1/call/c1/proposals/p1")
}

// MARK: Hands-free grant

/// Mode × grant × what the words are → the key the reply route asks for: `unlock` sends hands-free, `biometric` waits on
/// the phone for Face ID.
@Test func aHandsFreeGrantLiftsOnlyTheFaceIDASessionThatRunsWithoutAskingAdds() {
    let plain = RemoteReply(text: "Run the full check."), shell = RemoteReply(text: "  !git push --force")
    let keys = RemoteReply(text: "", mode: .keys, keys: [.enter])
    let asking: [PermissionMode?] = [.default, .plan, .acceptEdits]
    let withoutAsking: [PermissionMode?] = [.bypassPermissions, .auto, .dontAsk, .dangerFullAccess, .never]
    let unknown: [PermissionMode?] = [nil, PermissionMode(rawValue: "yolo")]
    for granted in [false, true] {
        for mode in asking {
            #expect(ConfirmPolicy.reply(plain, sessionMode: mode, granted: granted) == .unlock, "\(String(describing: mode)) \(granted)")
        }
        for mode in withoutAsking {
            #expect(ConfirmPolicy.reply(plain, sessionMode: mode, granted: granted) == (granted ? .unlock : .biometric), "\(String(describing: mode)) \(granted)")
        }
        // Unknown stays unknown: no grant makes a mode Side A can't read, or doesn't know, a safe one.
        for mode in unknown { #expect(ConfirmPolicy.reply(plain, sessionMode: mode, granted: granted) == .biometric, "\(String(describing: mode))") }
        // A shell command and keys take Face ID in every mode, granted or not.
        for mode in asking + withoutAsking + unknown {
            #expect(ConfirmPolicy.reply(shell, sessionMode: mode, granted: granted) == .biometric)
            #expect(ConfirmPolicy.reply(keys, sessionMode: mode, granted: granted) == .biometric)
        }
    }
    // Without a grant it is the reply rule as it was.
    for mode in asking + withoutAsking + unknown {
        #expect(ConfirmPolicy.reply(plain, sessionMode: mode, granted: false) == ConfirmPolicy.reply(plain, sessionMode: mode))
    }
    // The phone asks for the grant only where it changes something.
    #expect(withoutAsking.allSatisfy { ConfirmPolicy.handsFreeHelps(sessionMode: $0) })
    #expect(!(asking + unknown).contains { ConfirmPolicy.handsFreeHelps(sessionMode: $0) })
}

/// A slash command (Claude Code's `/logout`, `/clear`, `/permissions`, a repository's own command that runs bash) is never
/// lifted, nor are words with a character the screen doesn't show: one before a `!` or `/` would hide it from the rule.
@Test func aGrantNeverLiftsASlashCommandOrHiddenCharacters() {
    let mode = PermissionMode.bypassPermissions
    for text in ["/logout", "  /clear", "\n/permissions", "/deploy-prod now", "\u{200B}!rm -rf build", "\u{200B}/logout", "\u{FEFF}/exit",
                 "Run the check\u{0007}", "Run it\r\nthen push", "\u{202E}tsil", "Run\u{2060}it"] {
        #expect(ConfirmPolicy.reply(RemoteReply(text: text), sessionMode: mode, granted: true) == .biometric, "\(text.unicodeScalars.map(\.value))")
    }
    // Plain words keep the grant, over lines and with a tab, and a slash inside them is no command.
    for text in ["Run the full check.\nThen open a pull request.", "\tIndent the list", "Merge main/dev into it", "Café, naïve, 日本語"] {
        #expect(ConfirmPolicy.reply(RemoteReply(text: text), sessionMode: mode, granted: true) == .unlock, "\(text)")
    }
}

/// A hands-free reply goes no sooner than the voice proposed it: one for after the turn never reaches a running turn (a
/// steer, a note, or Claude's own queue, which it reads at its next step), and a stop never goes hands-free.
@Test func aHandsFreeReplyGoesNoSoonerThanProposed() {
    let followUp = RemoteReply(text: "t", mode: .followUp), queued = RemoteReply(text: "t", submit: .queue)
    let steer = RemoteReply(text: "t", submit: .steer), plain = RemoteReply(text: "t"), note = RemoteReply(text: "t", mode: .note)
    let queuedNote = RemoteReply(text: "t", mode: .note, submit: .queue), keys = RemoteReply(text: "", mode: .keys, keys: [.enter])
    for working in [false, true] {
        for agent: AgentProvider? in [.claude, .codex, nil] {
            #expect(CallDelivery.afterTurn.admits(followUp, working: working, agent: agent))
            #expect(!CallDelivery.afterTurn.admits(note, working: working, agent: agent) && !CallDelivery.afterTurn.admits(queuedNote, working: working, agent: agent))
            #expect([plain, steer, note, followUp, queued].allSatisfy { CallDelivery.now.admits($0, working: working, agent: agent) })
            #expect(![plain, followUp, queued].contains {
                CallDelivery.restart.admits($0, working: working, agent: agent) || CallDelivery(rawValue: "later").admits($0, working: working, agent: agent)
            })
            #expect(![CallDelivery.now, .afterTurn].contains { $0.admits(keys, working: working, agent: agent) })
        }
    }
    // Between turns, a plain reply is the next prompt. In one, it steers; queued, it waits only in Codex's queue.
    #expect([plain, steer, queued].allSatisfy { CallDelivery.afterTurn.admits($0, working: false, agent: .claude) })
    #expect(![plain, steer].contains { CallDelivery.afterTurn.admits($0, working: true, agent: .codex) })
    #expect(CallDelivery.afterTurn.admits(queued, working: true, agent: .codex))
    #expect(!CallDelivery.afterTurn.admits(queued, working: true, agent: .claude) && !CallDelivery.afterTurn.admits(queued, working: true, agent: nil))
}

@Test func theGrantIsSignedOverItsOwnSubject() throws {
    let offer = "v=0\r\na=group:BUNDLE 0\r\n"
    let plain = try ConfirmMessage.subject(callSession: "s1", offer: offer)
    #expect(try ConfirmMessage.subject(callSession: "s1", offer: offer, handsFree: false) == plain)
    let granting = try ConfirmMessage.subject(callSession: "s1", offer: offer, handsFree: true)
    #expect(granting == plain + ":handsFree" && granting != plain)
    #expect(try ConfirmMessage.subject(callSession: "s2", offer: offer, handsFree: true) != granting)
    // A session id can't carry the separator, so no subject reads as another's grant.
    #expect(throws: ConfirmMessage.Invalid.separator("sessionID")) { try ConfirmMessage.subject(callSession: "s1:x", offer: offer, handsFree: true) }
    #expect(Capability.callHandsFree.rawValue == "call.handsFree")
    #expect(CallRoute.handsFree("s1", "c1") == "/v1/sessions/s1/call/c1/hands-free")
}

@Test func handsFreeFieldsTravelAndAreLeftOutWhenAbsent() throws {
    let start = try JSONDecoder().decode(CallStart.self, from: Fixtures.data("CallStart.hands-free"))
    #expect(start.handsFree == true && start.voice == nil)
    let started = try JSONDecoder().decode(CallStarted.self, from: Fixtures.data("CallStarted.hands-free"))
    #expect(started.handsFree == true && started.maxSeconds == 1200)
    let update = try JSONDecoder().decode(CallUpdate.self, from: Fixtures.data("CallUpdate.hands-free"))
    #expect(update.handsFree == true && update.proposal?.handsFree == true && update.proposal?.state == .proposed)
    let reply = try JSONDecoder().decode(RemoteReply.self, from: Fixtures.data("RemoteReply.call"))
    #expect(reply.call == CallReply(callID: "call_9f3e1b2c4d5a6e7f", proposalID: "p3a91c0d2") && reply.text == update.proposal?.text)
    // An older Mac's or phone's bodies have none of them, and a newer one leaves them out unless they're true.
    #expect(try JSONDecoder().decode(RemoteReply.self, from: Fixtures.data("RemoteReply.follow-up")).call == nil)
    #expect(try object(RemoteReply(text: "t")).keys.contains("call") == false)
    #expect(try object(CallProposal(id: "p", text: "t", delivery: .now)).keys.contains("handsFree") == false)
    #expect(try object(CallUpdate(callID: "c", sessionID: "s", state: .live)).keys.contains("handsFree") == false)
    #expect(try roundTrips(CallStart(sdp: "o", handsFree: true)) == CallStart(sdp: "o", handsFree: true))
    // The reply's signature covers the proposal it names: the same words under another proposal sign differently.
    var named = RemoteReply(text: "t")
    named.call = CallReply(callID: "c", proposalID: "p1")
    var other = named
    other.call = CallReply(callID: "c", proposalID: "p2")
    #expect(try ConfirmMessage.subject(action: .reply, target: "s", body: named) != ConfirmMessage.subject(action: .reply, target: "s", body: other))
    #expect(try ConfirmMessage.subject(action: .reply, target: "s", body: named) != ConfirmMessage.subject(action: .reply, target: "s", body: RemoteReply(text: "t")))
}

@Test func aCallThePhoneCouldntStartTravelsAsAStepAndAPlainCode() throws {
    let failure = try JSONDecoder().decode(CallStartFailure.self, from: Fixtures.data("CallStartFailure.microphone"))
    #expect(failure == CallStartFailure(stage: .microphone, code: "NotReadableError"))
    #expect(try roundTrips(CallStartFailure(stage: .host, code: "call_off")) == CallStartFailure(stage: .host, code: "call_off"))
    #expect(try object(CallStartFailure(stage: .offer)).keys.sorted() == ["stage"])
    // Never words, a line break or markup: letters, digits, space and ._:- only, and short.
    #expect(CallStartFailure(stage: .offer, code: "Hello \"there\"\n<script>").code == "Hello therescript")
    #expect(CallStartFailure(stage: .offer, code: "URLError -1001").code == "URLError -1001")
    #expect(CallStartFailure(stage: .offer, code: "\n\"<>\"").code == nil)
    #expect(CallStartFailure.plain(String(repeating: "a", count: 200))?.count == CallStartFailure.longestCode)
    #expect(CallStartFailure.plain("é😀") == nil)
    #expect(Capability.callReport.rawValue == "call.report")
    #expect(CallRoute.failed("s1") == "/v1/sessions/s1/call/failed")
    #expect(CallStartStage(rawValue: "later").rawValue == "later")
}
