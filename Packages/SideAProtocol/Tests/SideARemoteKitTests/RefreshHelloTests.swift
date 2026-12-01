import Foundation
@testable import SideARemoteKit
import SideAProtocol
import SideAProtocolFixtures
import Testing

/// Calls turned on from the phone change what the Mac offers, and nothing on the events socket says so.
@Test func aHelloReadAgainBringsWhatTheMacNowOffers() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    try await until("the first hello") { await sync.state.hello != nil }
    #expect(await sync.state.hello?.capabilities.contains(.call) == false)

    var offers = try #require(try JSONSerialization.jsonObject(with: Fixtures.data("Hello.paired")) as? [String: Any])
    offers["capabilities"] = ((offers["capabilities"] as? [String]) ?? []) + ["call", "call.setup"]
    mac.hello(.init(body: try JSONSerialization.data(withJSONObject: offers)))
    let read = try await sync.refreshHello()
    #expect(read.capabilities.isSuperset(of: [.call, .callSetup]), "the caller has it at once")
    try await until("published") { await sync.state.hello?.capabilities.contains(.call) == true }

    // A Mac that no longer knows this phone says so, and that is not taken as what it offers.
    offers["paired"] = false
    offers["capabilities"] = ["events"]
    mac.hello(.init(body: try JSONSerialization.data(withJSONObject: offers)))
    let refused = try await sync.refreshHello()
    #expect(refused.paired == false)
    #expect(await sync.state.hello?.capabilities.contains(.call) == true)
    await sync.stop()
}
