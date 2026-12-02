import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// Held replies go in one run at a time. One held while a run is under way (a notification's reply read back as the app
/// comes forward) isn't in that run, and goes in the next one, not whenever the Mac next happens to say something.
@MainActor
final class HeldRunTests: XCTestCase {
    private final class Silent: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private let endpoint = Endpoint(macID: "heldrun", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"), serverKeyHash: "k",
                                    name: "Studio")

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    /// Live and caught up with two sessions whose mode wants Face ID for any reply, so a reply nobody tapped Send on
    /// settles at once, unsent, without asking for it or reaching the engine.
    private func link() async throws -> LiveLink {
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("heldrun-\(UUID().uuidString).sqlite"))
        let link = LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox, transport: Silent())
        link.attach(AppModel.unpaired())
        try await eventually("unpaired") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }
        var state = link.state
        state.hello = Hello(app: "1", build: 1, mac: MacInfo(id: "m", name: "Studio"), capabilities: [.confirmActions], epoch: "e", serverTime: 0,
                            endpoints: Endpoints(tailnet: "x"), keyID: "k")
        for session in ["s1", "s2"] {
            state.sessions[session] = RemoteSession(id: session, agent: .claude, title: session, project: "app", status: .working,
                                                    settings: SessionSettings(mode: .bypassPermissions), turnID: "t-\(session)")
        }
        state.connection = .live(since: Date.now.timeIntervalSince1970)
        state.epoch = "e"
        state.caughtUp = true
        link.apply(state)
        return link
    }

    private func held(_ session: SessionKey) -> ReplyFlight {
        ReplyFlight(session: session, turn: "bubble-\(session)", body: RemoteReply(text: "Go on."), at: Date.now.timeIntervalSince1970, phase: .waiting,
                    since: "t-\(session)", ceiling: .unlock)
    }

    func testAReplyHeldWhileTheHeldOnesGoGoesInTheNextRun() async throws {
        let link = try await link()
        let flights = link.flights
        flights.setFlight(held("s1"), item: "first")
        flights.deliverWaiting()
        // Before the run has taken a step.
        flights.setFlight(held("s2"), item: "second")
        flights.deliverWaiting()
        try await eventually("the first went its way") { flights.flights["first"]?.phase != .waiting }
        try await eventually("the second went its way too") { flights.flights["second"]?.phase != .waiting }
        XCTAssertEqual(flights.heldDelivery, .idle)
    }
}
