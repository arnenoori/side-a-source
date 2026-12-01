import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// Ending a call while it is still connecting hangs up the call the Mac goes on to start, rather than leaving it running
/// there until its lease lapses. Against a scripted Mac whose start answers only once the test lets it.
@MainActor
final class CallEndWhileStartingTests: XCTestCase {
    private final class SlowMac: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URLRequest] = []
        private var answers = false

        var requests: [URLRequest] { lock.withLock { seen } }
        func asked(_ method: String, _ path: String) -> Int { requests.filter { $0.httpMethod == method && $0.url?.path == path }.count }
        /// The Mac has started the call and answers its start.
        func answer() { lock.withLock { answers = true } }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { seen.append(request) }
            let status: Int, body: Data
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("POST", "/v1/sessions/s/call"):
                // URLSession gives up on a cancelled task's request at once; the Mac starts the call whatever the phone does.
                while !lock.withLock({ answers }) {
                    do { try await Task.sleep(for: .milliseconds(5)) } catch { throw URLError(.cancelled) }
                }
                (status, body) = (201, try JSONEncoder().encode(CallStarted(callID: "c1", sdp: "v=0 answer", leaseSeconds: 30)))
            case ("DELETE", "/v1/sessions/s/call/c1"): (status, body) = (204, Data())
            default: (status, body) = (404, Data())
            }
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badURL)
            }
            return (body, response)
        }

        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no events socket: the test plays the link's state") }
    }

    /// Audio whose offer is ready at once.
    private final class Offering: CallTransport {
        nonisolated deinit {}

        let events: AsyncStream<CallTransportEvent>
        private let heard: AsyncStream<CallTransportEvent>.Continuation

        init() { (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self) }

        func start(exchange: @escaping @MainActor (String) async throws -> String) async throws {
            heard.yield(.connecting)
            _ = try await exchange("v=0 offer")
            heard.yield(.connected)
        }

        func setMuted(_ muted: Bool) {}
        func end() async { heard.finish() }
    }

    private let endpoint = Endpoint(macID: "slowmac", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"), serverKeyHash: "k",
                                    name: "Studio")

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    private func linked(_ mac: SlowMac) async throws -> (LiveLink, AppModel) {
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("slow-\(UUID().uuidString).sqlite"))
        let paired = PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone")
        let link = LiveLink(mac: paired, outbox: outbox, transport: mac)
        let live = MacTools.Live(engine: link.engine, paired: paired, outbox: outbox, sign: { _, _, _, _ in "v1.1.u.SIGNED" },
                                 signAfresh: { _, _, _ in nil })
        let model = AppModel(mac: MacConnection(name: "Studio", state: .live, lastSeen: .now), sessions: SessionsStore([], macID: "slowmac"),
                             requests: RequestsStore([]), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                             history: HistoryStore([]), isDemo: false, paired: true, live: live)
        model.link = link
        link.attach(model)
        try await eventually("the engine settles") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }
        var state = RemoteState()
        state.hello = Hello(app: "1", build: 1, mac: MacInfo(id: "slowmac", name: "Studio"), capabilities: [.call], epoch: "e", serverTime: 0,
                            endpoints: Endpoints(tailnet: "x"), keyID: "k")
        state.epoch = "e"
        state.connection = .live(since: 1)
        state.sessions["s"] = RemoteSession(id: "s", agent: .claude, title: "Fix the build", project: "app", status: .working)
        link.apply(state)
        try await eventually("the tools see the Mac") { model.tools.can(.call) }
        return (link, model)
    }

    func testEndingWhileConnectingHangsUpTheCallTheMacGoesOnToStart() async throws {
        let mac = SlowMac()
        let (link, model) = try await linked(mac)
        let call = CallModel(sessionID: "s", macID: model.macID, model: model)
        call.dial { .success(CallLine(transport: Offering(), host: MacCallHost(session: "s", tools: model.tools, link: link))) }
        try await eventually("the start is on its way") { mac.asked("POST", "/v1/sessions/s/call") == 1 }
        call.end()
        try await eventually("over") { call.state.isOver }
        mac.answer()
        try await eventually("hung up at the Mac") { mac.asked("DELETE", "/v1/sessions/s/call/c1") == 1 }
    }
}
