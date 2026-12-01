import Foundation
@testable import SideARemoteKit
import SideAProtocol
import Testing

/// When the network comes back, the attempt it starts reads Connecting at once rather than No Network until it ends.
@Test func theNetworkComingBackReadsConnectingWhileTheFirstAttemptRuns() async throws {
    let mac = FakeMac()
    mac.helloFails(URLError(.notConnectedToInternet))
    let sync = try engine(mac)
    await sync.setNetwork(false)
    await sync.start()
    try await until("no network") { await sync.state.connection.cause == .noNetwork }

    let hello = mac.hold("/v1/hello")
    mac.helloFails(nil)
    await sync.setNetwork(true)
    try await until("the hello is asked") { hello.arrived > 0 }
    #expect(await sync.state.connection == .connecting, "not No Network while the Mac is being reached")
    hello.open()
    await sync.stop()
}
