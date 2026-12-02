import Foundation
@testable import SideARemoteKit
import Testing

struct PathsSharedTests {
    struct NoCredentials: CredentialStore {
        func token(for macID: String) async throws -> String? { nil }
        func setToken(_ token: String?, for macID: String) async throws {}
    }

    func endpoint(_ macID: String) -> Endpoint {
        Endpoint(macID: macID, baseURL: URL(string: "https://127.0.0.1:9")!, serverKeyHash: "pin", name: macID)
    }

    @Test func eachMacHasItsOwnPathsUntilItIsForgotten() {
        let a = Paths.shared(for: endpoint("mac-a"), credentials: NoCredentials())
        let b = Paths.shared(for: endpoint("mac-b"), credentials: NoCredentials())
        #expect(a !== b)
        #expect(Paths.shared(for: endpoint("mac-a"), credentials: NoCredentials()) === a)
        Paths.forget(macID: "mac-a")
        #expect(Paths.shared(for: endpoint("mac-a"), credentials: NoCredentials()) !== a)
        #expect(Paths.shared(for: endpoint("mac-b"), credentials: NoCredentials()) === b)
        Paths.forget(macID: "mac-a"); Paths.forget(macID: "mac-b")
    }

    /// Pairing over the relay makes paths of its own, which nothing forgets: once let go of, their recheck of the direct
    /// addresses every 15 s must not keep them, and their relay socket, alive.
    @Test func pathsLetGoOfOnTheRelayStopRechecking() async throws {
        let relayed = Endpoint(macID: "mac-r", baseURL: URL(string: "https://127.0.0.1:9")!, serverKeyHash: "pin", name: "mac-r",
                               relay: RelayRoute(url: URL(string: "https://relay.example")!, installID: "i", ticket: "t"))
        var timing = Paths.Timing()
        timing.recheck = 0.01
        var paths: Paths? = Paths(endpoint: relayed, timing: timing, monitorNetwork: false) { "SideA-Pair i.t" }
        await paths?.switchTo(.relay)
        final class Watch: @unchecked Sendable { weak var paths: Paths? }
        let watch = Watch()
        watch.paths = paths
        paths = nil
        try await until("released") { watch.paths == nil }
    }

    /// Wi-Fi drops and is back while the drop is still settling. The network held is then the one the phone is on, so the
    /// next drop is heard as a change rather than taken for the one before.
    @Test func aNetworkBackWhileADropSettlesIsTheOneHeld() async throws {
        let paths = Paths(endpoint: endpoint("mac-n"), monitorNetwork: false)
        await paths.networkUpdate("satisfied wifien0")
        let dropped = Task { await paths.networkUpdate("unsatisfied ") }
        try await until("the drop settling") { await paths.networkChangedAt != nil }
        await paths.networkUpdate("satisfied wifien0")
        await dropped.value
        #expect(await paths.lastNetwork == "satisfied wifien0")
    }

    @Test func aClientHeldOverAnUnpairFindsNoPathAndStartsNothing() async {
        let paths = Paths.shared(for: endpoint("mac-c"), credentials: NoCredentials())
        let client = RemoteClient(endpoint: endpoint("mac-c"), credentials: NoCredentials(), transport: RoutedTransport(paths: paths))
        Paths.forget(macID: "mac-c")
        for _ in 0..<100 where await paths.path() != nil { await Task.yield() }
        #expect(await paths.path() == nil)
        await #expect(throws: URLError.self) { _ = try await client.send(try await client.request("GET", "/v1/hello")) }
    }
}
