import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// A call that never starts says why on its end screen, in this phone's log, and, where the Mac can be reached and reads
/// it (`call.report`), in the Mac's log: against a scripted Mac in this process, with audio that makes its offer at once.
@MainActor
final class CallStartTests: XCTestCase {
    /// The Mac's start route answering with `start`, and its report route.
    private final class RefusingMac: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URLRequest] = []
        private var _start: (status: Int, body: Data)

        init(_ status: Int, _ code: String, _ message: String) { _start = (status, Self.error(code, message)) }

        var start: (status: Int, body: Data) {
            get { lock.withLock { _start } }
            set { lock.withLock { _start = newValue } }
        }

        static func error(_ code: String, _ message: String) -> Data {
            Data(#"{"error":{"code":"\#(code)","message":"\#(message)","retryable":false}}"#.utf8)
        }

        var reports: [CallStartFailure] {
            lock.withLock { seen }.filter { $0.httpMethod == "POST" && $0.url?.path == "/v1/sessions/s/call/failed" }
                .compactMap { $0.httpBody.flatMap { try? JSONDecoder().decode(CallStartFailure.self, from: $0) } }
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { seen.append(request) }
            let (status, body): (Int, Data) = switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("POST", "/v1/sessions/s/call"): start
            case ("POST", "/v1/sessions/s/call/failed"): (204, Data())
            default: (404, Data())
            }
            if status == 0 { throw URLError(.timedOut) }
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

    private let endpoint = Endpoint(macID: "startmac", baseURL: URL(string: "https://100.64.0.9:47800")!, serverKeyHash: "k", name: "Studio")

    private func eventually(_ what: String, within seconds: Double = 10, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    private func linked(_ mac: RefusingMac, reports: Bool = true) async throws -> (LiveLink, AppModel) {
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("start-\(UUID().uuidString).sqlite"))
        let paired = PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone")
        let link = LiveLink(mac: paired, outbox: outbox, transport: mac)
        let live = MacTools.Live(engine: link.engine, paired: paired, outbox: outbox, sign: { _, _, _, _ in "v1.1.u.SIGNED" },
                                 signAfresh: { _, _, _ in nil })
        let model = AppModel(mac: MacConnection(name: "Studio", state: .live, lastSeen: .now), sessions: SessionsStore([], macID: "startmac"),
                             requests: RequestsStore([]), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                             history: HistoryStore([]), isDemo: false, paired: true, live: live)
        model.link = link
        link.attach(model)
        try await eventually("the engine settles") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }
        var state = RemoteState()
        state.hello = Hello(app: "1", build: 1, mac: MacInfo(id: "startmac", name: "Studio"), capabilities: reports ? [.call, .callReport] : [.call],
                            epoch: "e", serverTime: 0, endpoints: Endpoints(tailnet: "x"), keyID: "k")
        state.epoch = "e"
        state.connection = .live(since: 1)
        state.sessions["s"] = RemoteSession(id: "s", agent: .claude, title: "Fix the build", project: "app", status: .working)
        link.apply(state)
        try await eventually("the tools see the Mac") { model.tools.can(.call) }
        return (link, model)
    }

    private func dial(_ model: AppModel, _ link: LiveLink) async throws -> CallModel {
        let call = CallModel(sessionID: "s", macID: model.macID, model: model)
        call.dial { .success(CallLine(transport: Offering(), host: MacCallHost(session: "s", tools: model.tools, link: link))) }
        try await eventually("over") { call.state.isOver }
        return call
    }

    /// Every refusal the Mac's start route gives is said in its own words on the end screen, with calling again offered
    /// only where it can help, and each is reported to the Mac by its code.
    func testEachRefusalFromTheMacSaysWhyAndIsReported() async throws {
        struct Refusal {
            let status: Int, code: String, message: String
            let kind: CallTrouble.Kind, title: String, again: Bool
        }
        let cases = [
            Refusal(status: 503, code: "call_off", message: "Turn on Calls and add an OpenAI key in Side A's Settings on the Mac.", kind: .callsOff,
                    title: "Calls Are Off", again: false),
            Refusal(status: 409, code: "call_busy", message: "The Mac is already on a call.", kind: .busy, title: "Already on a Call", again: true),
            Refusal(status: 502, code: "call_key_refused", message: "OpenAI refused the Mac's key.", kind: .keyRefused, title: "OpenAI Refused the Key",
                    again: false),
            Refusal(status: 504, code: "call_unreachable", message: "The Mac couldn't reach OpenAI.", kind: .openAIUnreachable,
                    title: "Couldn't Reach OpenAI", again: true),
            Refusal(status: 502, code: "call_failed", message: "Invalid voice.", kind: .provider("Invalid voice."), title: "OpenAI Couldn't Start the Call",
                    again: true),
            Refusal(status: 429, code: "call_limited", message: "This hour's call minutes are used up.", kind: .limited, title: "Call Minutes Used Up",
                    again: false),
            Refusal(status: 404, code: "session_not_found", message: "That session isn't on the Mac any more.",
                    kind: .refused("That session isn't on the Mac any more."), title: "Your Mac Refused the Call", again: true),
        ]
        let mac = RefusingMac(503, "call_off", "")
        let (link, model) = try await linked(mac)
        for (index, refusal) in cases.enumerated() {
            mac.start = (refusal.status, RefusingMac.error(refusal.code, refusal.message))
            let call = try await dial(model, link)
            guard case .trouble(let trouble)? = call.state.end else { return XCTFail("\(refusal.code) ended \(String(describing: call.state.end))") }
            XCTAssertEqual(trouble.kind, refusal.kind, refusal.code)
            XCTAssertEqual(trouble.stage, .host, refusal.code)
            let shown = CallScreen.describe(.trouble(trouble), host: .macos)
            XCTAssertEqual(shown.title, refusal.title, refusal.code)
            XCTAssertEqual(shown.again, refusal.again, refusal.code)
            XCTAssertFalse(shown.detail?.isEmpty ?? true, refusal.code)
            try await eventually("\(refusal.code) reported") { mac.reports.count == index + 1 }
            XCTAssertEqual(mac.reports.last, CallStartFailure(stage: .host, code: refusal.code))
        }
    }

    /// A Mac that doesn't answer the start in time: the call says so, rather than sitting on Connecting.
    func testAStartTheMacNeverAnswersTimesOut() async throws {
        let mac = RefusingMac(0, "", "")
        let (link, model) = try await linked(mac)
        // AppRoot owns this in the app; the call's weak reference must survive the delayed failure here too.
        defer { withExtendedLifetime(model) {} }
        let call = try await dial(model, link)
        guard case .trouble(let trouble)? = call.state.end else { return XCTFail("ended \(String(describing: call.state.end))") }
        XCTAssertEqual(trouble.kind, .timedOut)
        XCTAssertEqual(CallScreen.describe(.trouble(trouble), host: .macos).detail, "Your Mac didn't answer in time.")
        try await eventually("reported") { mac.reports.map(\.stage) == [.host] }
        XCTAssertEqual(mac.reports.first?.code, "URLError -1001")
    }

    /// The microphone switched off is said with the way to turn it on, and the Mac hears where the call stopped.
    func testTheMicrophoneSwitchedOffIsReported() async throws {
        let mac = RefusingMac(503, "call_off", "")
        let (_, model) = try await linked(mac)
        let call = CallModel(sessionID: "s", macID: model.macID, model: model)
        call.dial { .failure(.microphone) }
        try await eventually("over") { call.state == .ended(.microphone) }
        XCTAssertEqual(CallScreen.describe(.microphone).title, "Microphone Is Off")
        try await eventually("reported") { mac.reports == [CallStartFailure(stage: .microphone, code: "denied")] }
    }

    /// A Mac that predates the report route is never sent it, and a hang-up, the app leaving or the Mac's own end is
    /// never reported: the Mac logs its own ends.
    func testOnlyAFailedStartIsReportedAndOnlyToAMacThatReadsIt() async throws {
        let old = RefusingMac(503, "call_off", "")
        let (_, oldModel) = try await linked(old, reports: false)
        await oldModel.tools.reportFailedCall("s", CallStartFailure(stage: .offer, code: "NotReadableError"))
        XCTAssertTrue(old.reports.isEmpty)

        for end in [CallEnd.hungUp, .left, .closed(.callsOff)] { XCTAssertNil(end.failure(connected: false), "\(end)") }
        XCTAssertEqual(CallEnd.dropped.failure(connected: true), CallStartFailure(stage: .live, code: "connection_failed"))
        let broke = CallEnd.trouble(CallTrouble(.microphoneStopped, at: .microphone, code: "track_ended"))
        XCTAssertEqual(broke.failure(connected: true)?.stage, .live)
    }
}
