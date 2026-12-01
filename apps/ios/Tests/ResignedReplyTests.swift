import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// A reply signed again, or held and sent later, goes as a new outbox item under the Idempotency-Key it first went with.
/// The Mac's receipts and the row it names (`replyID`) go by that key, so the bubble follows the key, not the item, and
/// leaves when its row arrives instead of staying beside it.
@MainActor
final class ResignedReplyTests: XCTestCase {
    private final class Silent: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private let endpoint = Endpoint(macID: "resigned", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"), serverKeyHash: "k",
                                    name: "Studio")

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    func testABubbleSentAgainUnderItsFirstKeyLeavesWhenTheRowForThatKeyArrives() async throws {
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("resigned-\(UUID().uuidString).sqlite"))
        let model = AppModel.unpaired()
        let link = LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox, transport: Silent())
        link.attach(model)
        try await eventually("unpaired") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }

        let now = Date.now
        let turn = model.transcripts.send("Run the migration", to: "s", at: now)
        link.flights.setFlight(ReplyFlight(session: "s", turn: turn.id, body: RemoteReply(text: turn.text), at: now.timeIntervalSince1970,
                                           phase: .queued(resigned: true), key: "first-key"), item: "signed-again")
        link.apply(link.state)
        model.transcripts.mark(turn.id, in: "s", .sent)
        let row = TranscriptMessage(seq: 0, uuid: "u0", role: .user, at: now.timeIntervalSince1970 + 2, text: "Run the migration please",
                                    replyID: "first-key")
        model.transcripts.set([row], hasEarlier: false, for: "s")
        XCTAssertEqual(model.transcripts.outgoing["s"]?.map(\.id), [], "the row the Mac named for its key is this reply")
    }
}
