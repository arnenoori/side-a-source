import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

final class DeviceKeysTests: XCTestCase {
    private let mac = "test-mac-\(UUID().uuidString.prefix(8))"

    override func tearDown() { DeviceKeys.delete(for: mac) }

    func testAnUnlockSignatureVerifies() async throws {
        guard let keys = DeviceKeys.create(for: mac) else { throw XCTSkip("no keys on this simulator") }
        DeviceKeys.promote(for: mac)
        XCTAssertTrue(DeviceKeys.has(.unlock, for: mac))
        let subject = try XCTUnwrap(ConfirmMessage.subject(requestID: "r1", answer: .allow(confirmDestructive: false)))
        let signed = await DeviceKeys.header(.unlock, macID: mac, deviceID: "d1", purpose: .allow, subject: subject)
        let header = try XCTUnwrap(signed)
        let signature = try XCTUnwrap(ConfirmSignature(header: header))
        XCTAssertEqual(signature.signer, .unlock)
        XCTAssertTrue(signature.verify(publicKey: keys.unlock, macID: mac, deviceID: "d1", purpose: .allow, subject: subject,
                                       now: Date.now.timeIntervalSince1970))
        XCTAssertFalse(signature.verify(publicKey: keys.unlock, macID: mac, deviceID: "d1", purpose: .allow, subject: "r2:allow",
                                        now: Date.now.timeIntervalSince1970))
        XCTAssertFalse(signature.verify(publicKey: keys.confirm, macID: mac, deviceID: "d1", purpose: .allow, subject: subject,
                                        now: Date.now.timeIntervalSince1970))
    }

    func testNewKeysSignOnlyOnceTheirPairingIsKept() async throws {
        guard let old = DeviceKeys.create(for: mac) else { throw XCTSkip("no keys on this simulator") }
        XCTAssertFalse(DeviceKeys.has(.unlock, for: mac))
        DeviceKeys.promote(for: mac)
        let new = try XCTUnwrap(DeviceKeys.create(for: mac))
        let subject = try XCTUnwrap(ConfirmMessage.subject(requestID: "r1", answer: .allow(confirmDestructive: false)))
        func signedBy(_ key: String) async throws -> Bool {
            let signed = await DeviceKeys.header(.unlock, macID: mac, deviceID: "d1", purpose: .allow, subject: subject)
            let header = try XCTUnwrap(signed)
            return try XCTUnwrap(ConfirmSignature(header: header)).verify(publicKey: key, macID: mac, deviceID: "d1", purpose: .allow,
                                                                         subject: subject, now: Date.now.timeIntervalSince1970)
        }
        let before = try await signedBy(old.unlock)
        XCTAssertTrue(before)
        DeviceKeys.promote(for: mac)
        let after = try await signedBy(new.unlock)
        XCTAssertTrue(after)
    }

    /// iOS unlocks the phone for a notification's Reply, so the app's own lock, up in a background launch, doesn't stop it.
    func testANotificationReplyIsSignedWhileTheAppIsLocked() async throws {
        guard let keys = DeviceKeys.create(for: mac) else { throw XCTSkip("no keys on this simulator") }
        DeviceKeys.promote(for: mac)
        DeviceKeys.appLocked = true
        defer { DeviceKeys.appLocked = false }
        let paired = PairedMac(endpoint: Endpoint(macID: mac, baseURL: URL(string: "https://100.64.0.9:47800")!, serverKeyHash: "k", name: "Studio"),
                               deviceID: "d1", deviceName: "iPhone")
        let reply = RemoteReply(text: "go on", turnID: "t1")
        let signed = await NotificationAnswer.signature(reply, to: "s1", mac: paired)
        let header = try XCTUnwrap(signed)
        let subject = try ConfirmMessage.subject(action: .reply, target: "s1", body: reply)
        XCTAssertTrue(try XCTUnwrap(ConfirmSignature(header: header)).verify(publicKey: keys.unlock, macID: mac, deviceID: "d1", purpose: .action,
                                                                            subject: subject, now: Date.now.timeIntervalSince1970))
        let inApp = await paired.sign(.unlock, purpose: .action, subject: subject)
        XCTAssertNil(inApp)
    }

    func testForgettingTheMacDeletesItsKeys() throws {
        guard DeviceKeys.create(for: mac) != nil else { throw XCTSkip("no keys on this simulator") }
        DeviceKeys.promote(for: mac)
        _ = DeviceKeys.create(for: mac)
        DeviceKeys.delete(for: mac)
        DeviceKeys.promote(for: mac)
        XCTAssertFalse(DeviceKeys.has(.unlock, for: mac))
        XCTAssertFalse(DeviceKeys.has(.confirm, for: mac))
    }
}
