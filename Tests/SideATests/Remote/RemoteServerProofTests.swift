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
        #expect(session.phase == (event == .save ? .paired(request.device) : .stopped(.unsaved)))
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

@MainActor @Test func aPhoneThatOnlySaysIPhoneIsCalledByItsModel() throws {
    let pin = Data(repeating: 7, count: 32)
    let session = PairingSession(installID: "you")
    defer { session.end() }
    let phone = Curve25519.KeyAgreement.PrivateKey()
    let request = PairRequest(code: session.code.code, device: DeviceInfo(name: "iPhone", model: "iPhone18,1", system: "iOS", app: "1", build: 1, capabilities: []),
                              deviceID: Data(repeating: 1, count: 16).base64URL, devicePublicKey: phone.publicKey.rawRepresentation.base64URL,
                              deviceSecretHash: Data(count: 32).base64URL, serverKeyHash: pin.base64URL)
    let pending = try session.submit(request, spki: pin).get()
    #expect(session.attempt.flatMap { PairingSheet.announcement(.confirm($0)) }?.hasPrefix("Pair iPhone 17 Pro?") == true)
    session.decide(.pair)
    session.finished(pending.attemptID, saved: true)
    #expect(PairingSheet.announcement(session.phase) == "Paired with iPhone 17 Pro.")

    let devices = AccountStore.forTest().remote.devices
    try devices.add(RemoteDevice(id: "d1", name: "iPad", model: "iPad16,3", system: "iPadOS", app: "1", build: 1,
                                 hash: Data(count: 32), secretHash: "", created: 0), replacing: nil)
    #expect(devices.name("d1") == "iPad Pro 11-inch (M4)" && devices.name("d2") == nil)
}

@MainActor @Test func aPhoneRenamedOnThisMacKeepsThatNameUntilItIsTakenBack() throws {
    let remote = AccountStore.forTest().remote
    // As saved before phones could be renamed.
    let saved = #"{"id":"d1","name":"iPhone","model":"iPhone18,1","system":"iOS","app":"1","build":1,"hash":"","secretHash":"","created":0}"#
    let phone = try JSONDecoder().decode(RemoteDevice.self, from: Data(saved.utf8))
    try remote.devices.add(phone, replacing: nil)
    func named() -> String? { remote.devices.name("d1") }
    #expect(named() == "iPhone 17 Pro" && remote.devices.devices[0].modelIfNotItsName == nil)

    remote.rename("d1", to: "  Work\u{202E} phone ")
    #expect(named() == "Work phone" && remote.devices.devices[0].modelIfNotItsName == "iPhone 17 Pro")
    var again = phone
    again.name = "Alex’s iPhone"
    try remote.devices.add(again, replacing: nil)
    #expect(named() == "Work phone")
    let reinstalled = RemoteDevice(id: "d2", name: "Alex’s iPhone", model: "iPhone18,1", system: "iOS", app: "1", build: 2, hash: Data(), secretHash: "", created: 1)
    try remote.devices.add(reinstalled, replacing: "d1")
    #expect(remote.devices.name("d2") == "Work phone" && remote.devices.devices.count == 1)

    for back in ["", " \u{200B}", "Alex’s iPhone"] {
        remote.rename("d2", to: "Work phone")
        remote.rename("d2", to: back)
        #expect(remote.devices.devices[0].givenName == nil && remote.devices.name("d2") == "Alex’s iPhone")
    }
}

/// A device in neither list keeps its access with nothing in Settings to take it away.
@MainActor @Test func everyPairedDeviceIsInExactlyOneOfTheTwoLists() throws {
    let remote = AccountStore.forTest().remote
    func pair(_ id: String, _ model: String, computer: String? = nil) throws {
        try remote.devices.add(RemoteDevice(id: id, name: id, model: model, system: "", app: "1", build: 1, hash: Data(count: 32), secretHash: "",
                                            created: 0, computer: computer), replacing: nil)
    }
    try pair("phone", "iPhone18,1")
    try pair("tablet", "iPad16,3")
    try pair("both-ways", "Mac", computer: "")
    try pair("older-link", "Mac", computer: "alex-mac")
    try pair("one-way", "Computer", computer: "alex-server")
    try pair("never-said-who", "Mac", computer: "")
    let link = ComputerLink(mac: MacInfo(id: "alex-mac", name: "alex-mac"), endpoints: Endpoints(tailnet: "127.0.0.1:1"), serverKeyHash: Data(count: 32).base64URL,
                            token: "t", deviceID: "d", deviceSecret: Data(count: 32).base64URL)
    _ = try remote.computers.accept(link, device: "both-ways", controller: remote)

    let linked = try #require(remote.computers.all.first)
    let phones = remote.devices.phones.map(\.id), oneWay = remote.oneWayComputers.map(\.id)
    let behindALink = remote.devices.devices.filter(linked.admits).map(\.id)
    #expect(phones == ["phone", "tablet"])
    #expect(oneWay == ["one-way", "never-said-who"])
    #expect(behindALink == ["both-ways", "older-link"])
    #expect((phones + oneWay + behindALink).sorted() == remote.devices.devices.map(\.id).sorted())
}

@Test func whileTheRelayWorksTheMacIsReachableAndAsksForNothing() {
    func reach(_ relay: TunnelClient.Status, relayOn: Bool = true, _ tailscale: TailscaleStatus.State?, tailnet: Bool = false, wifi: Bool = false,
               blocked: Bool = false, _ readiness: RemoteController.PairReadiness = .ready) -> Reach {
        Reach(readiness: readiness, relayOn: relayOn, relay: relay, tailscale: tailscale.map { TailscaleStatus(state: $0) },
              tailnet: tailnet, wifi: wifi, firewallBlocks: blocked)
    }
    for state in [nil, .notInstalled, .stopped, .needsLogin, .noAddress, .ready] as [TailscaleStatus.State?] {
        let works = reach(.connected, state)
        #expect(works.way == .anywhere)
        #expect(![works.tailscale, works.tailscaleOnPhone, works.firewall].contains(.asks), "\(String(describing: state))")
    }
    #expect(reach(.connected, .notInstalled).tailscale == .hidden)
    #expect(reach(.connected, .stopped).tailscale == .says)
    #expect(reach(.connected, .ready, tailnet: true, blocked: true).firewall == .says)

    let failing = reach(.waiting("Can't reach the relay"), .stopped, .starting)
    #expect(failing.way == .unreachable && failing.tailscale == .asks)
    #expect(reach(.waiting("Can't reach the relay"), .notInstalled, .starting).tailscale == .asks)
    #expect(reach(.connecting, .notInstalled, .starting).tailscale == .hidden)
    #expect(reach(.connecting, .stopped, .starting).way == nil)
    #expect(reach(.off, relayOn: false, .ready, tailnet: true).way == .tailscale)
    #expect(reach(.off, relayOn: false, .ready, tailnet: true).tailscaleOnPhone == .asks)
    #expect(reach(.off, relayOn: false, .ready, tailnet: true, wifi: true).way == .tailscaleAndWiFi)
    #expect(reach(.off, relayOn: false, .notInstalled, wifi: true).way == .wifi)
    let shut = reach(.off, relayOn: false, .ready, tailnet: true, blocked: true)
    #expect(shut.way == nil && shut.firewall == .asks)
}

@MainActor @Test func onceAPhoneIsPairedOnlyAnOldOneOfItsKindIsAskedAboutAndOnlyOnce() throws {
    let remote = AccountStore.forTest().remote, day = 86_400.0, now = Date(timeIntervalSince1970: 100 * day)
    func pair(_ id: String, _ model: String, paired: Double, seen: Double?, computer: String? = nil) throws {
        try remote.devices.add(RemoteDevice(id: id, name: "", model: model, system: "", app: "1", build: 1, hash: Data(), secretHash: "",
                                            created: paired * day, lastSeen: seen.map { $0 * day }, computer: computer), replacing: nil)
    }
    func asked() -> String? { remote.devices.outlived(now: now)?.id }
    #expect(asked() == nil)
    try pair("older", "iPhone16,2", paired: 10, seen: 60)
    #expect(asked() == nil)
    try pair("used-last", "iPhone17,1", paired: 20, seen: 92.9)
    try pair("in-use", "iPhone15,4", paired: 30, seen: 93.1)
    try pair("tablet", "iPad16,3", paired: 40, seen: 41)
    try pair("computer", "Mac", paired: 41, seen: 42, computer: "alex-mac")
    try pair("new", "iPhone18,1", paired: 100, seen: nil)
    #expect(asked() == "used-last")
    remote.keep("used-last")
    #expect(asked() == "older")
    remote.revoke("older")
    #expect(asked() == nil)
    try pair("new-tablet", "iPad17,1", paired: 100.1, seen: nil)
    #expect(asked() == "tablet")

    let tablet = try #require(remote.devices.outlived(now: now))
    #expect(PairingSheet.question(tablet, among: remote.devices.phones) == "Unpair iPad Pro 11-inch (M4)?")
    try pair("same-model", "iPad16,3", paired: 100.2, seen: nil)
    #expect(PairingSheet.question(tablet, among: remote.devices.phones) == "Unpair the old iPad Pro 11-inch (M4)?")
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
