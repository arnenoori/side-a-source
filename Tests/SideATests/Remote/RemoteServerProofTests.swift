import CryptoKit
import Foundation
import Network
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@Test func deviceListReadFailureNeverLooksLikeRevocation() async throws {
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let server = RemoteServer(identity: identity, epoch: "e1") { _, _ in HTTPResponse(status: 200) }
    defer { server.stop() }
    server.serve(addresses: [], port: 0, names: ["alex.local"])
    let token = DeviceToken.make()
    let known = [(id: "alex", hash: DeviceToken.hash(token))]
    for (devices, pairedStatus) in [(known, 200), (nil, 503), (known, 200), ([], 401)] {
        server.setDevices(devices)
        for (path, bearer) in [("sessions", token), ("hello", token), ("ws/events", token), ("sessions", "unknown"), ("hello", nil)] {
            let parts = ["v1"] + path.split(separator: "/").map(String.init)
            let headers = [("Host", "alex.local")] + (bearer.map { [("Authorization", "Bearer \($0)")] } ?? [])
            let request = HTTPRequest(method: "GET", target: "/" + parts.joined(separator: "/"), path: parts,
                                      query: [:], headers: HTTPHeaders(headers), body: Data())
            let answer = await withCheckedContinuation { continuation in
                server.queue.async {
                    let transport = NWConnection(host: "127.0.0.1", port: .https, using: .tcp)
                    let connection = HTTPConnection(id: 1, connection: transport, server: server, source: UUID().uuidString)
                    server.handle(request, on: connection) { continuation.resume(returning: $0) }
                }
            }
            let expected = if bearer == nil { 200 }
            else if devices == nil { 503 }
            else if bearer != token { 401 }
            else if path == "hello" { 200 }
            else if path == "ws/events" && pairedStatus == 200 { 426 }
            else { pairedStatus }
            #expect(answer.status == expected, "\(path), state \(pairedStatus)")
            if expected == 503 {
                #expect(answer.headers["Retry-After"] == "5")
                #expect(answer.headers["WWW-Authenticate"] == nil)
                #expect(String(decoding: answer.body, as: UTF8.self).contains(#""code":"not_ready""#))
            }
        }
    }
    keychain.unlock()
}

private enum PairEvent: CaseIterable { case save, failToSave, collision, mismatch, timeout, wrongKey }

@MainActor @Test(arguments: PairEvent.allCases)
private func pairingOnlyApprovesAMatchingCurrentAttempt(_ event: PairEvent) async throws {
    let pin = Data(repeating: 7, count: 32)
    let installID = "you"
    let session = PairingSession(installID: installID)
    let now = Date()
    defer { session.end() }
    let code = session.code.code
    let phone = Curve25519.KeyAgreement.PrivateKey()
    let request = PairRequest(code: code, device: DeviceInfo(name: "alex", model: "iPhone", system: "iOS", app: "1", build: 1, capabilities: []),
                              deviceID: Data(repeating: 1, count: 16).base64URL, devicePublicKey: phone.publicKey.rawRepresentation.base64URL,
                              deviceSecretHash: Data(count: 32).base64URL, serverKeyHash: (event == .wrongKey ? Data(count: 32) : pin).base64URL)
    let pending = try session.submit(request, spki: pin, now: now).get()
    let attempt = try #require(session.attempt)
    let expected = try PairingTranscript.comparisonCode(code: code, nonce: pending.nonce, macPublicKey: pending.macPublicKey,
                                                       devicePublicKey: request.devicePublicKey, serverKeyHash: pin.base64URL)
    #expect(attempt.comparison == PairingTranscript.display(expected))
    #expect(session.takeApproved(pending.attemptID) == nil)
    switch event {
    case .save, .failToSave:
        session.decide(.pair)
        #expect(await session.wait(pending.attemptID) == .pair)
        session.finished("other", saved: true)
        #expect(session.phase == .pairing(attempt))
        session.finished(pending.attemptID, saved: event == .save)
        #expect(session.phase == (event == .save ? .paired("alex") : .stopped(.unsaved)))
        let approved = try #require(session.takeApproved(pending.attemptID))
        let mac = try #require(Secret.base64url(pending.macPublicKey))
        let key = try PushKey.derive(phone, peer: Curve25519.KeyAgreement.PublicKey(rawRepresentation: mac),
                                     macPublicKey: mac, devicePublicKey: phone.publicKey.rawRepresentation, installID: installID, deviceID: request.deviceID)
        #expect(approved.key == key)
    case .collision:
        #expect(throws: PairingSession.Refusal.busy) { try session.submit(request, spki: pin, now: now).get() }
        #expect(await session.wait(pending.attemptID) == .cancel && session.phase == .stopped(.twoDevices))
    case .mismatch:
        session.decide(.mismatch)
        #expect(await session.wait(pending.attemptID) == .mismatch)
    case .timeout:
        session.tick(now: now + 61)
        #expect(await session.wait(pending.attemptID) == .timeout)
    case .wrongKey:
        session.decide(.pair)
        #expect(await session.wait(pending.attemptID) == .mismatch)
    }
    #expect(session.takeApproved(pending.attemptID) == nil)
}

@MainActor @Test func aCorruptMoveJournalCannotBeOverwritten() throws {
    let root = TestRoots.make()
    let file = root.appendingPathComponent("runtime/moves/journal.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let corrupt = Data("{incomplete".utf8)
    try corrupt.write(to: file)
    let hosted = HostedSessions(root: root, bridge: { _ in Data() })
    let places = Moves.Places(claudeProjects: root.appendingPathComponent("projects"), codexStores: [], landing: root.appendingPathComponent("landing"))
    let moves = Moves(root: root, hosted: hosted, places: places, me: { MacInfo(id: "mac", name: "Mac") }, bridge: { _ in Data() }, live: { [] })
    #expect(moves.unreadable)
    #expect(throws: MoveFailure.self) { try moves.record { _ in } }
    #expect(try Data(contentsOf: file) == corrupt)
    #expect(moves.journal.all.isEmpty)
}
