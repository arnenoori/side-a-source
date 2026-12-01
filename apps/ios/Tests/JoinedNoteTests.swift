import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// A second note while one waits replaces it on the Mac, one mail slot per session: the joined note carries the waiting
/// one's photos as well as its words.
@MainActor
final class JoinedNoteTests: XCTestCase {
    private final class Silent: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private let endpoint = Endpoint(macID: "joined", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"),serverKeyHash: "k", name: "Studio")

    private func outbox() throws -> Outbox {
        try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("joined-\(UUID().uuidString).sqlite"))
    }

    private func link(_ outbox: Outbox) async throws -> (LiveLink, AppModel) {
        let model = AppModel.unpaired()
        let link = LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox, transport: Silent())
        link.attach(model)
        model.link = link
        try await eventually("unpaired") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }
        return (link, model)
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    private func sent(_ item: Outbox.Item) throws -> RemoteReply { try JSONDecoder().decode(RemoteReply.self, from: item.body) }

    private func waitingNote(_ link: LiveLink, _ model: AppModel, _ outbox: Outbox) async throws -> Outbox.Item {
        model.tools.attachments.giveBack(["p1"], of: "picked", to: "s")
        model.note("first", to: "s")
        try await eventually("queued") { await outbox.items(for: "joined").count == 1 }
        let first = await outbox.items(for: "joined")[0]
        XCTAssertEqual(try sent(first).attachments, ["p1"])
        try await eventually("in flight") { await outbox.flights(for: "joined")[first.id]?.phase == .queued(resigned: false) }
        var state = link.state
        state.outcomes[first.id] = .delivered(try JSONEncoder().encode(ReplyResult(delivery: .note, sessionID: "s")))
        link.apply(state)
        XCTAssertEqual(model.transcripts.pendingNote("s")?.state, .note)
        return first
    }

    func testASecondNoteSendsTheWaitingNotesPhotosWithItsOwn() async throws {
        let outbox = try outbox()
        let (link, model) = try await link(outbox)
        let first = try await waitingNote(link, model, outbox)
        model.tools.attachments.giveBack(["p2"], of: "picked-later", to: "s")
        model.note("second", to: "s")
        try await eventually("joined") { await outbox.items(for: "joined").contains { $0.id != first.id } }
        let items = await outbox.items(for: "joined")
        let joined = try XCTUnwrap(items.first { $0.id != first.id })
        XCTAssertEqual(try sent(joined).text, "first\n\nsecond")
        XCTAssertEqual(try sent(joined).attachments, ["p1", "p2"])
        XCTAssertTrue(model.tools.attachments.items("s").isEmpty, "the tray went with it")
    }

    func testASecondNoteWithNoPhotosOfItsOwnStillCarriesTheFirstNotes() async throws {
        let outbox = try outbox()
        let (link, model) = try await link(outbox)
        let first = try await waitingNote(link, model, outbox)
        model.reply("second", to: "s", mode: .note)
        try await eventually("joined") { await outbox.items(for: "joined").contains { $0.id != first.id } }
        let items = await outbox.items(for: "joined")
        let joined = try XCTUnwrap(items.first { $0.id != first.id })
        XCTAssertEqual(try sent(joined).attachments, ["p1"])
    }
}
