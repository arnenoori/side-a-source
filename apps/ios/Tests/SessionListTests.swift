import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class SessionListTests: XCTestCase {
    /// A host whose replies can change between connections, and which remembers what it was asked.
    private final class Host: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URLRequest] = []
        private var replies: [String: (status: Int, body: Data)]

        init(_ replies: [String: (status: Int, body: Data)]) { self.replies = replies }

        func asked(_ path: String) -> Int { lock.withLock { seen.filter { $0.url?.path == path }.count } }

        func reply(_ path: String, _ status: Int, _ body: Data) { lock.withLock { replies[path] = (status, body) } }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let reply = lock.withLock {
                seen.append(request)
                return replies[request.url?.path ?? ""] ?? (404, Data())
            }
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badURL)
            }
            return (reply.body, response)
        }

        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private func tools(_ host: Host) throws -> MacTools {
        let endpoint = Endpoint(macID: "list", baseURL: try XCTUnwrap(URL(string: "https://100.64.0.9:47800")), serverKeyHash: "k", name: "MacBook Pro")
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("list-\(UUID().uuidString).sqlite"))
        let engine = SyncEngine(endpoint: endpoint, credentials: KeychainCredentials(), outbox: outbox, transport: host)
        return MacTools(.live(.init(engine: engine, paired: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox)))
    }

    private func state(live: Bool, sessions: [RemoteSession] = []) -> RemoteState {
        var state = RemoteState()
        state.hello = Hello(app: "1", build: 1, mac: MacInfo(id: "list", name: "MacBook Pro"), capabilities: [.history], epoch: "e",
                            serverTime: 0, endpoints: Endpoints(tailnet: "x"), keyID: "k")
        state.epoch = "e"
        state.connection = live ? .live(since: 1) : .connecting
        state.sessions = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        return state
    }

    private func session(_ conversation: String, title: String) -> RemoteSession {
        RemoteSession(id: "s-\(conversation)", conversationID: conversation, agent: .claude, title: title, project: "app", status: .idle)
    }

    private func past(_ id: String, pinned: Bool = false, custom: String? = nil) -> PastSession {
        PastSession(id: id, agent: .claude, title: custom ?? id, project: "app", pinned: pinned, customTitle: custom)
    }

    private func request(_ id: String, session: SessionKey?, at: Double) -> RemoteRequest {
        RemoteRequest(id: id, sessionID: session, agent: .claude, tool: "Bash", action: .command("ls"), headline: "Allow Bash", risk: .normal,
                      answers: [.allow, .deny], title: "t", arrivedAt: at)
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    // MARK: The waiting capsule

    func testTheCapsuleOffersWhatTheOtherSessionsAskBesideAnOpenOne() {
        let x = request("rx", session: "x", at: 1), y = request("ry", session: "y", at: 2), headless = request("rh", session: nil, at: 3)
        let code = Route.code(CodePayload(id: "c", language: nil, code: "ls"))
        XCTAssertEqual(WaitingCapsule.compact([x, y], path: [.session("x", mac: "m1")]).map(\.id), ["ry"], "the older request is the open session's")
        XCTAssertEqual(WaitingCapsule.compact([x, y], path: [.session("y", mac: "m1")]).map(\.id), ["rx"])
        XCTAssertEqual(WaitingCapsule.compact([x, y, headless], path: [.session("x", mac: "m1")]).map(\.id), ["ry", "rh"])
        XCTAssertEqual(WaitingCapsule.compact([x], path: [.session("x", mac: "m1")]), [])
        XCTAssertEqual(WaitingCapsule.compact([x, y], path: []), [], "the list's own rows say it")
        XCTAssertEqual(WaitingCapsule.compact([x, y], path: [.session("x", mac: "m1"), code]), [], "only over a session's page")

        XCTAssertEqual(WaitingCapsule.split([x, y], selected: .session("x", mac: "m1")).map(\.id), ["ry"])
        XCTAssertEqual(WaitingCapsule.split([x, y], selected: nil).map(\.id), ["rx", "ry"])
        XCTAssertEqual(WaitingCapsule.split([x, y], selected: .account("a", mac: "m1")).map(\.id), ["rx", "ry"])
        XCTAssertEqual(WaitingCapsule.split([x], selected: .session("x", mac: "m1")), [])
    }

    // MARK: Incidents

    func testAnIncidentEveryComputerReportsShowsOnce() {
        let outage = Incident(id: "i1", title: "Elevated errors", status: .investigating, url: "https://status.claude.com/incidents/i1")
        let codex = Incident(id: "i2", provider: .codex, title: "Slow responses", status: .identified, url: "https://status.openai.com/incidents/i2")
        XCTAssertEqual(IncidentList.open([[outage], [outage, codex]]).map(\.id), ["i1", "i2"])
        XCTAssertEqual(IncidentList.open([[outage]]).map(\.id), ["i1"])
        XCTAssertEqual(IncidentList.open([]), [])
    }

    func testAnIncidentShowsAtTheFurthestStatusAnyComputerRead() {
        let early = Incident(id: "i1", title: "Elevated errors", status: .investigating, url: "u")
        let later = Incident(id: "i1", title: "Elevated errors", status: .monitoring, url: "u")
        let over = Incident(id: "i1", title: "Elevated errors", status: .resolved, url: "u")
        XCTAssertEqual(IncidentList.open([[early], [later]]).map(\.status), [.monitoring])
        XCTAssertEqual(IncidentList.open([[later], [early]]).map(\.status), [.monitoring])
        XCTAssertEqual(IncidentList.open([[early], [over]]), [], "a computer that read it resolved is the later one")
        XCTAssertEqual(IncidentList.open([[over]]), [])
    }

    // MARK: Titles

    func testATitleGivenHereShowsOnlyUntilTheMacsRowMovesOn() {
        let rename = PinsAndTitles.Rename(title: "Phone name", over: "Old")
        XCTAssertEqual(PinsAndTitles.title(mac: "Old", rename: rename), "Phone name", "the Mac hasn't caught up")
        XCTAssertEqual(PinsAndTitles.title(mac: "Mac name", rename: rename), "Mac name", "renamed on the Mac since")
        XCTAssertEqual(PinsAndTitles.title(mac: "Mac name", rename: nil), "Mac name")

        XCTAssertEqual(PinsAndTitles.rename(past("c", custom: "Phone name"), macTitle: "Old"), rename)
        XCTAssertNil(PinsAndTitles.rename(past("c", custom: "Phone name"), macTitle: "Phone name"), "the Mac's row got there first")
        XCTAssertNil(PinsAndTitles.rename(past("c", custom: "Phone name"), macTitle: nil), "no row to show it over")
        XCTAssertNil(PinsAndTitles.rename(past("c"), macTitle: "Old"), "a cleared title")

        let renames = ["a": rename, "b": rename, "c": rename]
        XCTAssertEqual(Set(PinsAndTitles.spent(renames, macTitles: ["a": "Old", "b": "Phone name"])), ["b"])
    }

    func testTheMacsNameWinsOverOneThisPhoneReadEarlier() async throws {
        let host = Host(["/v1/history": (200, try JSONEncoder().encode(HistoryPage(sessions: [past("c", pinned: true, custom: "Phone name")])))])
        let tools = try tools(host)
        tools.apply(state(live: true, sessions: [session("c", title: "Phone name")]))
        try await until("read") { tools.past.rows["c"] != nil }
        let renamedOnMac = session("c", title: "Mac name")
        tools.apply(state(live: true, sessions: [renamedOnMac]))
        XCTAssertEqual(tools.title(for: renamedOnMac), "Mac name")
    }

    func testARenameHereShowsAtOnceAndGivesWayToTheMacsNextOne() async throws {
        let host = Host(["/v1/history": (200, try JSONEncoder().encode(HistoryPage(sessions: []))),
                         "/v1/history/c": (200, try JSONEncoder().encode(past("c", custom: "Phone name")))])
        let tools = try tools(host)
        let old = session("c", title: "Old")
        tools.apply(state(live: true, sessions: [old]))
        _ = try await tools.change("c", HistoryChange(title: "Phone name"))
        XCTAssertEqual(tools.title(for: old), "Phone name")
        tools.apply(state(live: true, sessions: [old]))
        XCTAssertEqual(tools.title(for: old), "Phone name", "a state sent before the rename")

        let caughtUp = session("c", title: "Phone name")
        tools.apply(state(live: true, sessions: [caughtUp]))
        XCTAssertEqual(tools.title(for: caughtUp), "Phone name")
        XCTAssertTrue(tools.past.renames.isEmpty)

        let renamedOnMac = session("c", title: "Mac name")
        tools.apply(state(live: true, sessions: [renamedOnMac]))
        XCTAssertEqual(tools.title(for: renamedOnMac), "Mac name")
        let renamedBack = session("c", title: "Old")
        tools.apply(state(live: true, sessions: [renamedBack]))
        XCTAssertEqual(tools.title(for: renamedBack), "Old", "a spent rename never comes back")
    }

    // MARK: Pins

    func testPinsAreReadOnceForEachConnection() async throws {
        let host = Host(["/v1/history": (200, try JSONEncoder().encode(HistoryPage(sessions: [past("c", pinned: true)])))])
        let tools = try tools(host)
        let row = session("c", title: "Fix the login redirect")
        tools.apply(state(live: false, sessions: [row]))
        XCTAssertEqual(host.asked("/v1/history"), 0, "not before the connection is up")
        tools.apply(state(live: true, sessions: [row]))
        try await until("pinned") { tools.isPinned(row) }
        tools.apply(state(live: true, sessions: [row]))
        tools.apply(state(live: true, sessions: [row]))

        host.reply("/v1/history", 200, try JSONEncoder().encode(HistoryPage(sessions: [past("c", pinned: false)])))
        tools.apply(state(live: false, sessions: [row]))
        tools.apply(state(live: true, sessions: [row]))
        try await until("unpinned on the Mac") { !tools.isPinned(row) }
        XCTAssertEqual(host.asked("/v1/history"), 2)

        host.reply("/v1/history", 200, try JSONEncoder().encode(HistoryPage(sessions: [past("c", pinned: true)])))
        await tools.loadPast()
        XCTAssertTrue(tools.isPinned(row), "a pull to refresh reads them again")
        XCTAssertEqual(host.asked("/v1/history"), 3)
    }

    func testAFailedReadWaitsForTheNextConnection() async throws {
        let host = Host(["/v1/history": (500, Data())])
        let tools = try tools(host)
        tools.apply(state(live: true))
        try await until("asked") { host.asked("/v1/history") == 1 }
        // Free again once the failed read has ended; give it back unused.
        try await until("the read ends") { tools.past.begin(again: true) }
        tools.past.finish(nil)
        tools.apply(state(live: true))
        XCTAssertEqual(host.asked("/v1/history"), 1)
    }

    func testAReadIsAskedOnceAConnectionIsUpAndNeverTwiceAtOnce() {
        let store = PinsAndTitles()
        XCTAssertFalse(store.begin(again: false), "not connected")
        store.note([RemoteSession](), live: true)
        XCTAssertTrue(store.begin(again: false))
        XCTAssertFalse(store.begin(again: false), "one is out")
        XCTAssertFalse(store.begin(again: true), "one is out")
        store.finish(HistoryPage(sessions: []))
        XCTAssertFalse(store.begin(again: false), "already read on this connection")
        store.note([RemoteSession](), live: true)
        XCTAssertFalse(store.begin(again: false))
        store.note([RemoteSession](), live: false)
        store.note([RemoteSession](), live: true)
        XCTAssertTrue(store.begin(again: false), "a new connection")
        store.finish(nil)
        XCTAssertTrue(store.begin(again: true))
    }

    func testThePageDecidesPinsButNotWhatThisPhoneChangedWhileItWasRead() {
        let rows = ["gone": past("gone", pinned: true), "mine": past("mine", pinned: true)]
        let page = [past("a", pinned: true), past("b", custom: "Named"), past("plain"), past("a", pinned: true, custom: "Listed again")]
        XCTAssertEqual(Set(PinsAndTitles.merged(rows, page: page, keeping: []).keys), ["a"], "unpinned on the Mac")
        XCTAssertNil(PinsAndTitles.merged(rows, page: page, keeping: [])["a"]?.customTitle, "the first listing of a row")
        let kept = PinsAndTitles.merged(rows, page: page, keeping: ["mine"])
        XCTAssertEqual(Set(kept.keys), ["a", "mine"])
        XCTAssertEqual(kept["mine"]?.pinned, true)
    }

    func testAPinMadeWhileTheListIsReadIsntUndoneByIt() {
        let store = PinsAndTitles()
        store.note([session("c", title: "t")], live: true)
        XCTAssertTrue(store.begin(again: false))
        store.set(past("c", pinned: true), renamed: false)
        store.finish(HistoryPage(sessions: []))
        XCTAssertTrue(store.isPinned("c"))
    }
}
