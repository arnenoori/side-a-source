import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class NotificationAnswerTests: XCTestCase {
    private final class Silent: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private struct NoToken: CredentialStore {
        func token(for macID: String) async throws -> String? { nil }
        func setToken(_ token: String?, for macID: String) async throws {}
    }

    private let endpoint = Endpoint(macID: "answers", baseURL: URL(string: "https://100.64.0.9:47800")!, serverKeyHash: "k", name: "Studio")

    private func outbox() throws -> Outbox {
        try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("answers-\(UUID().uuidString).sqlite"))
    }

    func testANotificationsAnswerIsTheItemTheAppMakes() async throws {
        let engine = SyncEngine(endpoint: endpoint, credentials: NoToken(), outbox: try outbox(), transport: Silent())
        for answer in [RemoteAnswer.allow(confirmDestructive: false), .deny(message: nil), .approvePlan(acceptEdits: true)] {
            let app = await engine.answer("r1", answer, confirm: "sig")
            XCTAssertEqual(NotificationAnswer.item(answer, to: "r1", macID: endpoint.macID, now: app.createdAt, confirm: "sig"), app)
        }
    }

    func testADenyAfterAQueuedAllowIsTheAnswerThatGoes() async throws {
        let outbox = try outbox()
        let client = RemoteClient(endpoint: endpoint, credentials: NoToken(), transport: Silent())
        let now = Date.now.timeIntervalSince1970
        let allow = NotificationAnswer.item(.allow(confirmDestructive: false), to: "r1", macID: endpoint.macID, now: now, confirm: nil)
        let deny = NotificationAnswer.item(.deny(message: nil), to: "r1", macID: endpoint.macID, now: now + 1, confirm: nil)
        let first = await NotificationAnswer.post(allow, in: outbox, via: client, mac: "Studio")
        XCTAssertEqual(first, .queued(mac: "Studio"))
        let second = await NotificationAnswer.post(deny, in: outbox, via: client, mac: "Studio")
        XCTAssertEqual(second, .queued(mac: "Studio"))
        let queued = await outbox.items(for: endpoint.macID).map(\.id)
        XCTAssertEqual(queued, [deny.id])
    }

    func testAnAnswerAfterOneBeingSentIsNotSaidToSettle() async throws {
        let outbox = try outbox()
        let client = RemoteClient(endpoint: endpoint, credentials: NoToken(), transport: Silent())
        let now = Date.now.timeIntervalSince1970
        let allow = NotificationAnswer.item(.allow(confirmDestructive: false), to: "r1", macID: endpoint.macID, now: now, confirm: nil)
        try await outbox.enqueue(allow)
        let claimed = await outbox.claim(for: endpoint.macID, by: "app", now: now)
        XCTAssertEqual(claimed?.id, allow.id)
        let deny = NotificationAnswer.item(.deny(message: nil), to: "r1", macID: endpoint.macID, now: now + 1, confirm: nil)
        let result = await NotificationAnswer.post(deny, in: outbox, via: client, mac: "Studio")
        XCTAssertFalse(result.settles)
        let queued = await outbox.items(for: endpoint.macID).map(\.id)
        XCTAssertEqual(queued, [allow.id])
    }

    func testAQueueDropFromTheMacGivesBackWhatWasQueued() async throws {
        let model = AppModel.unpaired()
        let link = LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: try outbox(), transport: Silent())
        link.attach(model)
        addTeardownBlock { @MainActor in link.stop() }
        let transcripts = model.transcripts
        let queued = transcripts.send("after this", to: "s")
        transcripts.mark(queued.id, in: "s", .queued)
        var state = RemoteState()
        state.queueDrops = ["s": 1]
        link.track(state)
        XCTAssertFalse(transcripts.outgoing["s"]?.contains { $0.id == queued.id } ?? false)
        XCTAssertEqual(transcripts.drafts["s"], "after this")

        let next = transcripts.send("and then", to: "s")
        transcripts.mark(next.id, in: "s", .queued)
        link.track(state)
        XCTAssertTrue(transcripts.outgoing["s"]?.contains { $0.id == next.id } ?? false)
    }
}
