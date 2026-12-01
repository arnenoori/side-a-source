import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// An Autopilot switch the Mac confirmed stays as the Mac answered: the answer goes into the sync state too, so the states
/// published before the Mac's own `autopilot.update` (a second later) don't flip it back.
@MainActor
final class AutopilotAdoptTests: XCTestCase {
    private final class Mac: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let (status, body): (Int, Data) = switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("POST", "/v1/autopilot"): (200, try JSONEncoder().encode(AutopilotState(enabled: true)))
            default: (404, Data())
            }
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badURL)
            }
            return (body, response)
        }

        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no events socket") }
    }

    private let endpoint = Endpoint(macID: "autopilot", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"), serverKeyHash: "k",
                                    name: "Studio")

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    func testTheMacsAnswerHoldsInTheSyncState() async throws {
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("autopilot-\(UUID().uuidString).sqlite"))
        let paired = PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone")
        let link = LiveLink(mac: paired, outbox: outbox, transport: Mac())
        let live = MacTools.Live(engine: link.engine, paired: paired, outbox: outbox, sign: { _, _, _, _ in "v1.1.c.SIGNED" },
                                 signAfresh: { _, _, _ in nil })
        let model = AppModel(mac: MacConnection(name: "Studio", state: .live, lastSeen: .now), sessions: SessionsStore([], macID: "autopilot"),
                             requests: RequestsStore([]), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                             history: HistoryStore([]), isDemo: false, paired: true, live: live)
        model.link = link
        link.attach(model)
        try await eventually("the engine settles") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }

        try await model.tools.setAutopilot(true)
        XCTAssertEqual(model.tools.autopilot?.enabled, true)
        let held = await link.engine.state.autopilot
        XCTAssertEqual(held?.enabled, true, "the next state published carries it")
    }
}
