import Foundation
@testable import SideA
import Testing

/// Remote off and on again makes a new event ring that counts from 0: a phone whose place was in the old one gets a
/// snapshot, not a replay from a seq that means something else now.
@MainActor @Test func remoteTurnedOffAndOnAgainStartsANewEpoch() async throws {
    let keychain = try TestKeychain()
    let remote = RemoteController(store: AccountStore(demo: true), keychain: keychain.store, addresses: ["127.0.0.1"], port: freePort())
    remote.on = true
    remote.start()
    defer { remote.tearDown() }
    #expect(await eventually { remote.hub != nil })
    let first = remote.epoch
    #expect(remote.hub?.epoch == first)

    remote.tearDown()
    remote.start()
    #expect(await eventually { remote.hub != nil })
    #expect(remote.epoch != first && remote.hub?.epoch == remote.epoch)
    #expect(remote.hello(paired: true).epoch == remote.epoch)
}
