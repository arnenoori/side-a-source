import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class SearchReachTests: XCTestCase {
    /// Answers `/v1/search` only when told to, so a search can be looked at while it's on its way.
    private actor SlowMac: Transport {
        private var waiting: [CheckedContinuation<Int, Never>] = []

        var asked: Bool { !waiting.isEmpty }

        func answer(_ status: Int) {
            waiting.forEach { $0.resume(returning: status) }
            waiting = []
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let status = await withCheckedContinuation { waiting.append($0) }
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (try JSONEncoder().encode(SearchResults(results: [])), response)
        }

        nonisolated func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private func live(_ transport: any Transport) throws -> AppModel {
        let endpoint = Endpoint(macID: "search", baseURL: try XCTUnwrap(URL(string: "https://100.64.0.9:47800")), serverKeyHash: "k", name: "Mac mini")
        let outbox = try proofOutbox()
        let engine = SyncEngine(endpoint: endpoint, credentials: KeychainCredentials(), outbox: outbox, transport: transport)
        let paired = PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone")
        let model = AppModel(mac: MacConnection(name: "Mac mini", state: .live, lastSeen: .now), sessions: SessionsStore([]), requests: RequestsStore([]),
                             transcripts: TranscriptStore([:]), accounts: AccountsStore([]), history: HistoryStore([]), isDemo: false, paired: true,
                             live: .init(engine: engine, paired: paired, outbox: outbox))
        model.tools.take([.search])
        return model
    }

    private func asked(_ mac: SlowMac) async throws {
        for _ in 0..<200 {
            if await mac.asked { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("never asked the Mac")
        await mac.answer(200)
    }

    private func two(_ state: MacConnection.State) -> [AppModel] {
        let mini = AppModel.demoSecond()
        mini.mac.state = state
        return [.demo(), mini]
    }

    func testAComputerOutOfReachIsNamedInsteadOfNoResults() async {
        let search = EarlierSearch()
        let macs = two(.offline(.macUnreachable))
        await search.search("nowhere-to-be-found", macs: macs)
        XCTAssertFalse(search.pending("nowhere-to-be-found", macs: macs))
        let reach = search.reach("nowhere-to-be-found", macs: macs)
        XCTAssertEqual(reach.title("nowhere-to-be-found"), "Nothing on MacBook Pro")
        XCTAssertEqual(reach.detail, "Mac mini is offline, so its past sessions weren't searched.")
        XCTAssertEqual(reach.action, .fix(.tryAgain))

        macs[1].mac.state = .live
        await search.search("nowhere-to-be-found", macs: macs)
        XCTAssertEqual(search.reach("nowhere-to-be-found", macs: macs), SearchReach(searched: ["MacBook Pro", "Mac mini"]), "back, and searched")
    }

    func testNothingIsSaidWhileAComputerIsStillAnsweringOrOnItsWayBack() async throws {
        let mac = SlowMac()
        let model = try live(mac)
        let search = EarlierSearch()
        let asking = Task { await search.search("relay", macs: [model]) }
        try await asked(mac)
        XCTAssertTrue(search.pending("relay", macs: [model]), "asked, and not answered yet")
        await mac.answer(200)
        await asking.value
        XCTAssertFalse(search.pending("relay", macs: [model]))
        XCTAssertTrue(search.reach("relay", macs: [model]).missed.isEmpty)

        let macs = two(.reconnecting(since: search.now))
        await search.search("relay", macs: macs)
        XCTAssertTrue(search.pending("relay", macs: macs))
        search.now += ConnectionNotice.tryingFor + 1
        XCTAssertFalse(search.pending("relay", macs: macs))
        XCTAssertEqual(search.reach("relay", macs: macs).missed.map(\.name), ["Mac mini"])
    }

    func testASearchThatFailedSaysSoAndOffersAnother() async throws {
        let mac = SlowMac()
        let model = try live(mac)
        let search = EarlierSearch()
        let asking = Task { await search.search("relay", macs: [model]) }
        try await asked(mac)
        await mac.answer(500)
        await asking.value
        let reach = search.reach("relay", macs: [model])
        XCTAssertEqual(reach.title("relay"), "Couldn't search Mac mini")
        XCTAssertEqual(reach.action, .searchAgain)
    }

    func testTheWordsForEachWayAComputerCanBeMissed() {
        func missed(_ name: String, _ why: SearchReach.Missed.Why, kind: HostOS = .macos) -> SearchReach.Missed {
            .init(id: name, name: name, kind: kind, why: why)
        }
        let away = SearchReach.Missed.Why.away(.offline(.macUnreachable)), asleep = SearchReach.Missed.Why.away(.offline(.macAsleep))
        let only = SearchReach(missed: [missed("Mac mini", away)])
        XCTAssertEqual(only.title("relay"), "Can't search Mac mini while it's offline")
        XCTAssertNil(only.detail, "the title says it all")

        let asleepOne = SearchReach(searched: ["A", "B"], missed: [missed("Mac mini", asleep)])
        XCTAssertEqual(asleepOne.title(" relay "), "No Results for “relay”")
        XCTAssertEqual(asleepOne.lines.map(\.text), ["Mac mini is asleep, so its past sessions weren't searched."])

        let three = SearchReach(searched: ["A"], missed: [missed("B", away), missed("C", asleep), missed("D", away)])
        XCTAssertEqual(three.lines.map(\.text), ["3 Macs are offline, so their past sessions weren't searched."])
        let mixed = SearchReach(searched: ["A"], missed: [missed("B", away), missed("box", away, kind: .linux), missed("D", away)])
        XCTAssertEqual(mixed.lines.map(\.text), ["3 computers are offline, so their past sessions weren't searched."])

        let old = SearchReach(missed: [missed("Mac mini", .tooOld)])
        XCTAssertEqual(old.title("relay"), "Update Side A on Mac mini to search its past sessions")
        XCTAssertNil(old.action)

        let removed = SearchReach(searched: ["A"], missed: [missed("Mac mini", .away(.offline(.revoked)))])
        XCTAssertEqual(removed.lines.map(\.text), ["Mac mini wasn't searched. This \(ThisDevice.kind) was removed from Mac mini."])
        XCTAssertNil(removed.action, "pairing again starts from its own capsule")

        let noTailscale = SearchReach(missed: [missed("Mac mini", .away(.offline(.tailscaleOff)))])
        XCTAssertEqual(noTailscale.title("relay"), "Can't search Mac mini", "the computer isn't what's off")
        XCTAssertEqual(noTailscale.action, .fix(.openTailscale))

        // A Linux host has no past sessions to search: not worth a line under every search that did find something.
        let linux = SearchReach(searched: ["A"], missed: [missed("box", .cannot, kind: .linux)])
        XCTAssertTrue(linux.lines.isEmpty)
        XCTAssertEqual(linux.detail, "box can't search its past sessions.")
    }
}
