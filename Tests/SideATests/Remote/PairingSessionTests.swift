import CryptoKit
import Foundation
@testable import SideA
import SideACore
import Testing

private let spki = Data(repeating: 7, count: 32)

private func request(_ code: String, saw key: Data = spki, phone: Curve25519.KeyAgreement.PrivateKey = .init()) -> PairRequest {
    PairRequest(code: code, device: DeviceInfo(name: "Arne’s iPhone", model: "iPhone18,1", system: "iOS 27.0", app: "1.0", build: 1, capabilities: []),
                deviceID: Secret.base64url(Data(Secret.bytes(16))), devicePublicKey: Secret.base64url(phone.publicKey.rawRepresentation),
                deviceSecretHash: Secret.base64url(Data(count: 32)), serverKeyHash: Secret.base64url(key))
}

@MainActor @Test func aRightCodeWaitsForPairAndBothSidesShareTheDigitsAndThePushKey() async throws {
    let session = PairingSession(installID: "XsFDif2r-oebU07VsxiVgA")
    defer { session.end() }
    #expect(throws: PairingSession.Refusal.wrong) { try session.submit(request("AAAAAAAA"), spki: spki).get() }
    let phone = Curve25519.KeyAgreement.PrivateKey()
    let code = session.code.code
    let pending = try session.submit(request(code, phone: phone), spki: spki).get()
    let attempt = try #require(session.attempt)
    let macKey = try #require(Secret.base64url(pending.macPublicKey))
    #expect(try PairingTranscript.display(PairingTranscript.comparisonCode(code: code.lowercased(), nonce: pending.nonce, macPublicKey: pending.macPublicKey,
                                                                            devicePublicKey: phone.publicKey.rawRepresentation.base64URL,
                                                                            serverKeyHash: spki.base64URL)) == attempt.comparison)
    #expect(attempt.keyMatches && session.knows(pending.attemptID))

    async let decision = session.wait(pending.attemptID)
    await settle()
    session.decide(.pair)
    #expect(await decision == .pair)
    #expect(session.phase == .pairing(attempt))
    session.decide(.mismatch)
    #expect(session.phase == .pairing(attempt))
    session.finished("someone-else", saved: true)
    #expect(session.phase == .pairing(attempt))
    session.finished(pending.attemptID, saved: true)
    #expect(session.phase == .paired("Arne’s iPhone"))
    let (approved, key) = try #require(session.takeApproved(pending.attemptID))
    let phoneSide = try PushKey.derive(phone, peer: Curve25519.KeyAgreement.PublicKey(rawRepresentation: macKey), macPublicKey: macKey,
                                       devicePublicKey: phone.publicKey.rawRepresentation, installID: "XsFDif2r-oebU07VsxiVgA",
                                       deviceID: attempt.request.deviceID)
    #expect(approved.id == pending.attemptID && key == phoneSide)
    #expect(session.takeApproved(pending.attemptID) == nil)
    #expect(throws: PairingSession.Refusal.expired) { try session.submit(request(code), spki: spki).get() }
}

@MainActor @Test func eachEndingSaysWhyAndADeviceThatWasntSavedIsntCalledPaired() throws {
    let session = PairingSession()
    defer { session.end() }
    var pending = try session.submit(request(session.code.code), spki: spki).get()
    session.decide(.pair)
    session.finished(pending.attemptID, saved: false)
    #expect(session.phase == .stopped(.unsaved))

    session.restart()
    _ = try session.submit(request(session.code.code), spki: spki).get()
    session.decide(.mismatch)
    #expect(session.phase == .stopped(.mismatch))

    session.restart()
    pending = try session.submit(request(session.code.code), spki: spki).get()
    session.tick(now: Date().addingTimeInterval(PairingSession.confirmTime + 1))
    #expect(session.phase == .stopped(.timeout) && session.knows(pending.attemptID))
    session.tick(now: Date().addingTimeInterval(10_000))
    #expect(session.phase == .stopped(.timeout))
}

@MainActor @Test func aSecondPhoneOnTheSameCodeVoidsBoth() async throws {
    let session = PairingSession()
    defer { session.end() }
    let first = try session.submit(request(session.code.code), spki: spki).get()
    async let decision = session.wait(first.attemptID)
    await settle()
    #expect(throws: PairingSession.Refusal.busy) { try session.submit(request(session.code.code), spki: spki).get() }
    #expect(await decision == .cancel)
    #expect(session.phase == .stopped(.twoDevices))
}

@MainActor @Test func aSubstitutedKeyNeverOffersPairAndSilenceTimesOut() async throws {
    let session = PairingSession()
    defer { session.end() }
    let other = try session.submit(request(session.code.code, saw: Data(count: 32)), spki: spki).get()
    #expect(session.attempt?.keyMatches == false)
    #expect(await session.wait(other.attemptID) == .mismatch)
    session.decide(.pair)
    #expect(session.takeApproved(other.attemptID) == nil)

    let late = PairingSession()
    defer { late.end() }
    let pending = try late.submit(request(late.code.code), spki: spki).get()
    async let decision = late.wait(pending.attemptID)
    await settle()
    late.tick(now: Date().addingTimeInterval(61))
    #expect(await decision == .timeout)
}

@MainActor @Test func thePairingLinkCarriesTheAddressesKeyAndCode() {
    #expect(PairingSession.link(address: "100.1.2.3:47800", lan: [], spki: spki, mac: MacInfo(id: "ab", name: "Arne’s Mac"), tailnetName: "t", code: "K7Q29XMD")
            == "https://getsidea.com/pair#v=2&a=100.1.2.3:47800&fp=\(Secret.base64url(spki))&n=Arne%E2%80%99s%20Mac&m=ab&t=t&c=K7Q29XMD")
    #expect(PairingSession.link(address: "192.168.1.20:47800", lan: ["192.168.1.20:47800", "10.0.0.7:47800"], spki: spki,
                                mac: MacInfo(id: "ab", name: "Mac"), tailnetName: nil, code: "K7Q29XMD")
            == "https://getsidea.com/pair#v=2&a=192.168.1.20:47800&l=192.168.1.20:47800,10.0.0.7:47800&fp=\(Secret.base64url(spki))&n=Mac&m=ab&c=K7Q29XMD")
}

@MainActor @Test func anUnusedCodeRenewsSixTimesThenStops() {
    let session = PairingSession()
    defer { session.end() }
    var codes: Set<String> = [session.code.code]
    var now = Date()
    for _ in 0..<6 {
        now = now.addingTimeInterval(301)
        session.tick(now: now)
        codes.insert(session.code.code)
    }
    #expect(session.renewed == 6 && codes.count == 7 && session.phase == .code)
    session.tick(now: now.addingTimeInterval(301))
    #expect(session.phase == .stopped(.expired))
    session.restart()
    #expect(session.renewing && session.renewed == 0 && session.phase == .code)
}

@MainActor @Test func thePhonesCancelOrAVanishedWaitPutsANewCodeUp() async throws {
    let session = PairingSession()
    defer { session.end() }
    session.dropGrace = .milliseconds(600)
    let first = session.code.code
    let pending = try session.submit(request(first), spki: spki).get()
    async let decision = session.wait(pending.attemptID, connection: 1)
    await settle()
    session.cancel("someone-else")
    #expect(session.attempt != nil)
    session.cancel(pending.attemptID)
    #expect(await decision == .cancel)
    #expect(session.phase == .code && session.code.code != first)
    #expect(throws: PairingSession.Refusal.wrong) { try session.submit(request(first), spki: spki).get() }

    let second = try session.submit(request(session.code.code), spki: spki).get()
    async let dropped = session.wait(second.attemptID, connection: 2)
    await settle()
    session.dropped(connection: 2)
    #expect(await dropped == .cancel)
    async let again = session.wait(second.attemptID, connection: 3)
    await settle()
    #expect(session.attempt?.id == second.attemptID)
    session.dropped(connection: 3)
    #expect(await again == .cancel)
    await eventually { session.attempt == nil }
    #expect(session.attempt == nil && session.phase == .code)
}

@MainActor private final class PairingRig {
    let keychain: TestKeychain
    let store: AccountStore
    let remote: RemoteController

    init(signs: @escaping @Sendable (RemoteKeychain.Identity) -> Bool = { _ in true }) throws {
        keychain = try TestKeychain()
        store = AccountStore.forTest()
        remote = RemoteController(store: store, keychain: keychain.store, addresses: ["127.0.0.1"], port: freePort())
        store.remote = remote
        remote.signs = signs
        remote.on = true
        remote.start()
    }

    func stop() { remote.endPairing(); remote.server?.stop() }

    func request(_ code: String, saw key: Data? = nil) -> PairRequest {
        PairRequest(code: code, device: DeviceInfo(name: "Arne’s iPhone", model: "iPhone18,1", system: "iOS 27.0", app: "1.0", build: 13, capabilities: []),
                    deviceID: Secret.base64url(Data(Secret.bytes(16))),
                    devicePublicKey: Secret.base64url(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
                    deviceSecretHash: Secret.base64url(Data(count: 32)), serverKeyHash: Secret.base64url(key ?? remote.spki ?? Data()))
    }
}

@MainActor @Test func pairIPhoneSaysWhatItWaitsFor() async throws {
    let gate = DispatchSemaphore(value: 0)
    let starting = try PairingRig(signs: { _ in gate.wait(); return true })
    #expect(starting.remote.pairReadiness == .starting)
    gate.signal()
    try #require(await eventually(15) { starting.remote.pairReadiness == .ready })
    starting.stop()

    let refused = try PairingRig(signs: { _ in false })
    defer { refused.stop() }
    try #require(await eventually(15) { refused.remote.pairReadiness == .keyBroken })
    #expect(refused.remote.server == nil)
}

@MainActor @Test func theSheetSaysPairedOnlyOnceTheDeviceIsSaved() async throws {
    let rig = try PairingRig()
    defer { rig.stop() }
    let remote = rig.remote
    try #require(await eventually(15) { remote.pairReadiness == .ready })
    remote.beginPairing()
    let session = try #require(remote.pairing)
    let pending = try session.submit(rig.request(session.code.code), spki: try #require(remote.spki)).get()
    session.decide(.pair)
    guard case .pairing = session.phase else { Issue.record("expected .pairing, got \(session.phase)"); return }
    #expect(remote.completePairing(pending.attemptID) != nil)
    #expect(session.phase == .paired("Arne’s iPhone") && remote.devices.devices.count == 1)
}
