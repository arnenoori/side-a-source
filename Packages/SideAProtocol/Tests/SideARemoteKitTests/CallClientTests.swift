import Foundation
@testable import SideARemoteKit
import SideAProtocol
import Testing

private let session = "8c1d2f3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f"

@Test func eachCallRouteIsAskedAsTheMacReadsIt() async throws {
    let mac = FakeMac()
    let started = CallStarted(callID: "c1", sdp: "v=0 answer", leaseSeconds: 30, maxSeconds: 1_200)
    let update = CallUpdate(callID: "c1", sessionID: session, state: .live, proposal: CallProposal(id: "p1", text: "Run the tests", delivery: .afterTurn))
    mac.respond { request in
        switch (request.httpMethod ?? "", request.url?.path ?? "") {
        case ("POST", "/v1/sessions/\(session)/call"): FakeMac.Reply(status: 201, body: json(started))
        case ("GET", "/v1/sessions/\(session)/call"), ("POST", "/v1/sessions/\(session)/call/c1/proposals/p1"): FakeMac.Reply(body: json(update))
        case ("POST", "/v1/sessions/\(session)/call/c1/lease"): FakeMac.Reply(body: json(CallLease(leaseSeconds: 30, state: .live)))
        case ("DELETE", "/v1/sessions/\(session)/call/c1"): FakeMac.Reply(status: 204)
        default: FakeMac.Reply(status: 404)
        }
    }
    let client = RemoteClient(endpoint: endpoint, credentials: Keys(token: "sa1_token"), transport: mac, cache: ResponseCache())

    #expect(try await client.startCall(session, CallStart(sdp: "v=0 offer"), confirm: "v1.1.u.AAAA", idempotencyKey: "start-1") == started)
    let start = try #require(mac.calls.last)
    #expect(start.value(forHTTPHeaderField: ConfirmSignature.header) == "v1.1.u.AAAA")
    #expect(start.value(forHTTPHeaderField: "Idempotency-Key") == "start-1")
    #expect(start.timeoutInterval == RemoteClient.callWaits)
    #expect(try JSONDecoder().decode(CallStart.self, from: try #require(start.httpBody)) == CallStart(sdp: "v=0 offer"))
    // No voice picked on the phone: the key is left out, so the Mac's Settings voice applies.
    let startBody = try #require(start.httpBody)
    let fields = try #require(try JSONSerialization.jsonObject(with: startBody) as? [String: Any])
    #expect(Set(fields.keys) == ["sdp"])

    #expect(try await client.call(session) == update)
    #expect(try await client.renewCall(session, "c1") == CallLease(leaseSeconds: 30, state: .live))
    let ack = CallProposalAck(outcome: .sent, item: CallSentItem(key: "reply-1", delivery: .queued))
    #expect(try await client.answerProposal(session, "c1", "p1", ack, idempotencyKey: "ack-1") == update)
    let answered = try #require(mac.calls.last)
    #expect(answered.value(forHTTPHeaderField: "Idempotency-Key") == "ack-1")
    #expect(try JSONDecoder().decode(CallProposalAck.self, from: try #require(answered.httpBody)) == ack)
    try await client.endCall(session, "c1")

    let asked = mac.calls.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }
    #expect(asked == ["POST /v1/sessions/\(session)/call", "GET /v1/sessions/\(session)/call", "POST /v1/sessions/\(session)/call/c1/lease",
                      "POST /v1/sessions/\(session)/call/c1/proposals/p1", "DELETE /v1/sessions/\(session)/call/c1"])
    // The Mac takes every POST and DELETE under a key, the lease and the hang-up included.
    #expect(mac.calls.filter { $0.httpMethod != "GET" }.allSatisfy { $0.value(forHTTPHeaderField: "Idempotency-Key")?.isEmpty == false })
    #expect(mac.calls[2].httpBody == nil, "the lease has no body")
}

@Test func aRefusedStartThrowsTheMacsError() async throws {
    let mac = FakeMac()
    mac.respond { _ in
        FakeMac.Reply(status: 409, body: Data(#"{"error":{"code":"call_busy","message":"Your Mac is already on a call.","retryable":false}}"#.utf8))
    }
    let client = RemoteClient(endpoint: endpoint, credentials: Keys(token: "sa1_token"), transport: mac, cache: ResponseCache())
    do {
        _ = try await client.startCall(session, CallStart(sdp: "o"), confirm: nil)
        Issue.record("started")
    } catch let failure as RemoteFailure {
        #expect(failure.status == 409 && failure.error.code == .callBusy && failure.error.message == "Your Mac is already on a call.")
    }
}

/// `call.update` comes to the calling device's sockets alone, with no `seq`: it reaches the state without moving the
/// sequence, so the events around it neither gap nor replay, and the socket stays up.
@Test func aCallUpdateFrameReachesTheStateOutsideTheSequence() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let socket = try await mac.socket(0)
    try socket.push(fixture: "ServerEvent.welcome")
    try socket.push(fixture: "ServerEvent.snapshot")
    try await until("snapshot") { await sync.state.seq == 41 }

    let first = CallUpdate(callID: "c1", sessionID: session, state: .live, proposal: CallProposal(id: "p1", text: "Run the tests", delivery: .now))
    func frame(_ update: CallUpdate) -> String {
        String(decoding: json(CallUpdateFrame(at: 1_800_000_000, update: update)), as: UTF8.self)
    }
    socket.push(raw: frame(first))
    try await until("the update") { await sync.state.call == first }
    socket.push(42, .hostedRemove(name: "sa-app-3f9c"))
    try await until("the next event") { await sync.state.seq == 42 }

    let ended = CallUpdate(callID: "c1", sessionID: session, state: .ended, ended: .leaseLapsed)
    socket.push(raw: #"{"at":1,"type":"call.update","data":{"callID":"c1"}}"#)
    socket.push(raw: frame(ended))
    try await until("the last update") { await sync.state.call == ended }
    #expect(await sync.state.seq == 42 && mac.sockets.count == 1, "no gap, no reconnect, and one that doesn't decode is passed over")
    await sync.stop()
}

@Test func aCallThatCouldntStartIsToldToTheMacAndGivenUpOnQuickly() async throws {
    let mac = FakeMac()
    mac.respond { _ in FakeMac.Reply(status: 204) }
    let client = RemoteClient(endpoint: endpoint, credentials: Keys(token: "sa1_token"), transport: mac, cache: ResponseCache())
    try await client.reportCallFailure(session, CallStartFailure(stage: .microphone, code: "NotReadableError"), idempotencyKey: "report-1")
    let report = try #require(mac.calls.last)
    #expect(report.httpMethod == "POST" && report.url?.path == "/v1/sessions/\(session)/call/failed")
    #expect(report.value(forHTTPHeaderField: "Idempotency-Key") == "report-1" && report.timeoutInterval == 10)
    #expect(try JSONDecoder().decode(CallStartFailure.self, from: try #require(report.httpBody)) == CallStartFailure(stage: .microphone, code: "NotReadableError"))
}
