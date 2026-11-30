import Foundation
import SideAProtocol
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
