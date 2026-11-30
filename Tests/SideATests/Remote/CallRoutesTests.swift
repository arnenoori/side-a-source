import CryptoKit
import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@MainActor
private final class CallRoutesScene {
    let store = AccountStore(demo: true)
    let unlocked = P256.Signing.PrivateKey(), faceID = P256.Signing.PrivateKey()
    let live: FakeLive
    let desk = CallDesk()
    let suite = "callroutes-\(UUID().uuidString)"

    init() async throws {
        live = try FakeLive()
        guard let defaults = UserDefaults(suiteName: suite) else { throw NoDefaults() }
        let base = try await live.base()
        let keys = ConfirmGate.Keys(confirm: faceID.publicKey.x963Representation.base64URL, unlock: unlocked.publicKey.x963Representation.base64URL)
        let replay = ConfirmGate.ReplayCache()
        store.remote.confirmCheck = { request, device, purpose, subject, needs in
            RemoteServer.confirm(request.headers[ConfirmSignature.header], macID: "mac", device: device, purpose: purpose, subject: subject, needs: needs,
                                 keys: keys, replay: replay)
        }
        let desk = desk
        store.remote.calls = CallBroker(defaults: defaults, sources: desk.sources, transport: OpenAILive(base: base, session: URLSession(configuration: .ephemeral)),
                                        publish: { update, device in desk.updates.append((update, device)) })
        store.remote.calls.timing.tick = 0.05
    }

    func close() {
        store.remote.calls.end(.remoteOff)
        live.stop()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func header(_ subject: String, purpose: ConfirmPurpose = .call) throws -> String {
        let at = Int(Date().timeIntervalSince1970)
        let text = Data(try ConfirmMessage.text(macID: "mac", deviceID: "d1", purpose: purpose, subject: subject, at: at).utf8)
        return ConfirmSignature(at: at, signer: .unlock, signature: try unlocked.signature(for: text).derRepresentation).headerValue
    }

    func call(_ method: String, _ path: String, _ body: Data = Data(), device: String = "d1", confirm: String? = nil) async -> HTTPResponse {
        let route = path.split(separator: "/").map(String.init)
        let request = HTTPRequest(method: method, target: "/" + path, path: route, query: [:],
                                  headers: HTTPHeaders([("Host", "100.64.0.1:47800")] + (confirm.map { [(ConfirmSignature.header, $0)] } ?? [])), body: body)
        return await RemoteRoutes.route(request, RemoteServer.Caller(device: device, connection: 1), store.remote)
    }
}

private func code(_ response: HTTPResponse) -> String? {
    ((try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["error"] as? [String: Any])?["code"] as? String
}

@MainActor @Test func theCallCapabilityNeedsCallsOnAndAKey() async throws {
    let scene = try await CallRoutesScene()
    defer { scene.close() }
    #expect(!scene.store.remote.capabilities.contains(.call))
    scene.store.remote.calls.set(true)
    #expect(scene.store.remote.capabilities.contains(.call))
    scene.desk.key = nil
    #expect(!scene.store.remote.capabilities.contains(.call))
    // Dictation's own capability doesn't move with it.
    #expect(scene.store.remote.capabilities.contains(.transcribe))
}

@MainActor @Test func startingACallTakesTheUnlockSignatureOverTheSessionAndTheExactOffer() async throws {
    let scene = try await CallRoutesScene()
    defer { scene.close() }
    let ask = CallStart(sdp: "v=0 offer\r\na=group:BUNDLE 0\r\n", voice: "marin")
    let body = try JSONEncoder().encode(ask)
    #expect(code(await scene.call("POST", "v1/sessions/s1/call", body)) == "confirm_required")
    let subject = try ConfirmMessage.subject(callSession: "s1", offer: ask.sdp)
    // Off until it's turned on, even signed.
    #expect(code(await scene.call("POST", "v1/sessions/s1/call", body, confirm: try scene.header(subject))) == "call_off")
    scene.store.remote.calls.set(true)
    let otherOffer = try ConfirmMessage.subject(callSession: "s1", offer: "v=0 other")
    #expect(code(await scene.call("POST", "v1/sessions/s1/call", body, confirm: try scene.header(otherOffer))) == "confirm_invalid")
    #expect(code(await scene.call("POST", "v1/sessions/s1/call", body, confirm: try scene.header(subject, purpose: .action))) == "confirm_invalid")
    #expect(scene.live.created.isEmpty)

    let started = await scene.call("POST", "v1/sessions/s1/call", body, confirm: try scene.header(subject))
    #expect(started.status == 201)
    let answer = try JSONDecoder().decode(CallStarted.self, from: started.body)
    #expect(answer.sdp == "v=0 answer 1" && scene.live.attaches.count == 1)
    #expect(scene.live.created.first?.body["session"]?["audio"]?["output"]?["voice"]?.string == "marin")

    let read = await scene.call("GET", "v1/sessions/s1/call")
    #expect(try JSONDecoder().decode(CallUpdate.self, from: read.body) == CallUpdate(callID: answer.callID, sessionID: "s1", state: .live))
    #expect(code(await scene.call("GET", "v1/sessions/s1/call", device: "d2")) == "call_not_owner")
    let lease = await scene.call("POST", "v1/sessions/s1/call/\(answer.callID)/lease")
    #expect(try JSONDecoder().decode(CallLease.self, from: lease.body) == CallLease(leaseSeconds: CallRoute.leaseSeconds, state: .live))
    #expect(code(await scene.call("POST", "v1/sessions/s1/call/\(answer.callID)/lease", device: "d2")) == "call_not_owner")
    #expect(code(await scene.call("POST", "v1/sessions/s1/call/nope/lease")) == "call_not_found")
    let ack = try JSONEncoder().encode(CallProposalAck(outcome: .discarded))
    #expect(code(await scene.call("POST", "v1/sessions/s1/call/\(answer.callID)/proposals/p1", ack)) == "call_proposal_gone")
    // One call per Mac.
    let second = try ConfirmMessage.subject(callSession: "s1", offer: "v=0 second")
    #expect(code(await scene.call("POST", "v1/sessions/s1/call", try JSONEncoder().encode(CallStart(sdp: "v=0 second")),
                                  confirm: try scene.header(second))) == "call_busy")
    #expect(code(await scene.call("DELETE", "v1/sessions/s1/call/\(answer.callID)", device: "d2")) == "call_not_owner")
    #expect(await scene.call("DELETE", "v1/sessions/s1/call/\(answer.callID)").status == 204)
    let after = await scene.call("GET", "v1/sessions/s1/call")
    #expect(try JSONDecoder().decode(CallUpdate.self, from: after.body).ended == .hungUp)
    #expect(await eventually { scene.live.commands("session.close").count == 1 })
}
