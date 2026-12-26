import Foundation
@testable import SideA
import Testing

/// A taken port's failure doesn't outlast the port: read as the next one's, a free port would be passed over.
@MainActor @Test func aFailureGoesWithItsPort() async throws {
    let other = try SocketFront(address: "127.0.0.1", port: 0, queue: DispatchQueue(label: "test.other")) { nil }
    defer { other.cancel() }
    let keychain = try TestKeychain()
    let server = RemoteServer(identity: try #require(try keychain.store.identity()), epoch: "e1") { _, _ in RemoteRoutes.json(200, ["ok": true]) }
    defer { server.stop() }
    server.serve(addresses: ["127.0.0.1"], port: other.port)
    #expect(await eventually { server.listenerStates["127.0.0.1"] == .portInUse })
    server.serve(addresses: [], port: other.port)
    #expect(await eventually { server.listenerStates.isEmpty })
}

/// Every port taken: the settings say what to do, and Try Again listens once the other app has let go.
@MainActor @Test func tryingAgainListensOnceAPortIsFree() async throws {
    // From the kernel's range, above the last port Side A would move to by itself.
    let other = try SocketFront(address: "127.0.0.1", port: 0, queue: DispatchQueue(label: "test.other")) { nil }
    let store = AccountStore.forTest(), keychain = try TestKeychain()
    let prefs = RemotePrefs(defaults: temporaryDefaults())
    prefs.enabled = true
    prefs.anywhere = false
    let remote = RemoteController(store: store, keychain: keychain.store, prefs: prefs, addresses: ["127.0.0.1"], port: other.port)
    remote.busyFor = .milliseconds(10)
    remote.start()
    defer { remote.tearDown() }
    try #require(await eventually { remote.pairReadiness == .cantListen(RemoteController.noPort) }, "\(remote.pairReadiness)")
    other.cancel()
    #expect(await eventually {
        if remote.portsRanOut { remote.tryListening() }
        return remote.pairReadiness == .ready
    }, "\(remote.pairReadiness)")
    #expect(remote.port == other.port)
}
