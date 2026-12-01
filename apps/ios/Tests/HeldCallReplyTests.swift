import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// A hands-free call's instruction held while the Mac was out of reach goes, once it is back, as the call's proposal still:
/// under the call's grant, not as a reply nobody tapped that needs Face ID.
@MainActor
final class HeldCallReplyTests: XCTestCase {
    private final class Silent: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private let endpoint = Endpoint(macID: "held", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"), serverKeyHash: "k", name: "Studio")
    private let grant = CallReply(callID: "c1", proposalID: "p1")

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    private func link(_ capabilities: Set<Capability>) async throws -> LiveLink {
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString).sqlite"))
        let model = AppModel.unpaired()
        let link = LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox, transport: Silent())
        link.attach(model)
        try await eventually("unpaired") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }
        var state = link.state
        state.hello = Hello(app: "1", build: 1, mac: MacInfo(id: "m", name: "Studio"), capabilities: capabilities, epoch: "e", serverTime: 0,
                            endpoints: Endpoints(tailnet: "x"), keyID: "k")
        state.sessions["s"] = RemoteSession(id: "s", agent: .claude, title: "Fix the build", project: "app", status: .working,
                                            settings: SessionSettings(mode: .bypassPermissions))
        link.apply(state)
        return link
    }

    private func held() -> ReplyFlight {
        var body = RemoteReply(text: "Run the full check.")
        body.call = grant
        return ReplyFlight(session: "s", turn: "t", body: body, at: Date.now.timeIntervalSince1970, phase: .waiting, ceiling: .unlock)
    }

    func testAHeldCallInstructionStillNamesItsProposalAndGoesUnderTheGrant() async throws {
        let link = try await link([.confirmActions, .callHandsFree])
        let body = link.flights.refreshed(held())
        XCTAssertEqual(body.call, grant)
        XCTAssertEqual(link.flights.signingLevel(body, session: "s", asked: nil), .unlock, "the grant covers it: no Face ID")
    }

    func testAMacWithoutTheGrantIsNotSentTheField() async throws {
        let link = try await link([.confirmActions])
        XCTAssertNil(link.flights.refreshed(held()).call)
    }
}
