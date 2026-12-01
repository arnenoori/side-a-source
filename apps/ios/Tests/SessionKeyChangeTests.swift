import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import UIKit
import XCTest
@testable import SideARemote

/// A session's key changes under an open page after `/clear`, a resume, or a Codex `pid-…` key becoming its thread id. The
/// page follows the session to the new key, with what was typed, the Not-sent line and the tray's photos, instead of
/// calling it ended and offering to resume a conversation that is still running.
@MainActor
final class SessionKeyChangeTests: XCTestCase {
    private final class Silent: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private let endpoint = Endpoint(macID: "rekey", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"), serverKeyHash: "k", name: "Studio")

    private func row(_ id: SessionKey, hosted: String? = nil) -> RemoteSession {
        RemoteSession(id: id, agent: .claude, title: "Fix the build", project: "app", status: .working, hosted: hosted)
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    func testThePageFollowsTheKeyTheMacNamed() {
        let store = SessionsStore([row("new")])
        XCTAssertNil(store.successor(of: "old", hosted: nil), "nothing named it")
        store.noteReplaced(["old": "new"])
        XCTAssertEqual(store.successor(of: "old", hosted: nil), "new")
        XCTAssertNil(store.successor(of: "new", hosted: nil), "a session still listed stays where it is")
    }

    /// After a reconnect the snapshot names no old keys: a hosted session is found again by its hosted name.
    func testAHostedSessionIsFoundByItsNameWhenNothingNamedIt() {
        let store = SessionsStore([row("thread-2", hosted: "sa-app-3f9c"), row("other", hosted: "sa-app-77aa")])
        XCTAssertEqual(store.successor(of: "pid-41-100", hosted: "sa-app-3f9c"), "thread-2")
        XCTAssertNil(store.successor(of: "pid-41-100", hosted: "sa-app-0000"), "an ended one has no row to go to")
        XCTAssertNil(store.successor(of: "pid-41-100", hosted: nil))
    }

    func testANamedKeyThatIsNotListedYetIsNotFollowed() {
        let store = SessionsStore([])
        store.noteReplaced(["old": "new"])
        XCTAssertNil(store.successor(of: "old", hosted: nil))
    }

    func testTheLinkPassesTheMacsRenamesToTheList() async throws {
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("rekey-\(UUID().uuidString).sqlite"))
        let model = AppModel.unpaired()
        let link = LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox, transport: Silent())
        link.attach(model)
        try await eventually("unpaired") { link.state.connection == .unpaired }
        addTeardownBlock { @MainActor in link.stop() }
        var state = link.state
        state.epoch = "e"
        state.sessions["new"] = row("new")
        state.replaced = ["old": "new"]
        link.apply(state)
        XCTAssertEqual(model.sessions.replaced, ["old": "new"])
        XCTAssertEqual(model.sessions.successor(of: "old", hosted: nil), "new")
    }

    func testWhatWasTypedTheUnsentLineAndThePhotosGoAlong() {
        let model = AppModel.unpaired()
        model.transcripts.drafts["old"] = "and then the docs"
        model.transcripts.unsent["old"] = TranscriptStore.Unsent(text: "run it", reason: "No.", item: nil)
        model.tools.attachments.giveBack(["p1"], of: "picked", to: "old")
        model.carryOver("old", to: "new")
        XCTAssertEqual(model.transcripts.drafts["new"], "and then the docs")
        XCTAssertNil(model.transcripts.drafts["old"])
        XCTAssertEqual(model.transcripts.unsent["new"]?.text, "run it")
        XCTAssertNil(model.transcripts.unsent["old"])
        XCTAssertEqual(model.tools.attachments.ready("new"), ["p1"])
        XCTAssertTrue(model.tools.attachments.items("old").isEmpty)
    }

    func testAPhotoUploadingWhenTheKeyChangesFinishesUnderTheNewOne() async throws {
        let tray = ComposerAttachments()
        var released = false
        tray.preparer = { data in (data, UIImage()) }
        tray.uploader = { _ in
            while !released { try await Task.sleep(for: .milliseconds(5)) }
            return "up1"
        }
        tray.add(Data([1, 2, 3]), to: "old")
        try await eventually("read and uploading") { tray.items("old").first.map { !$0.data.isEmpty && $0.state == .uploading } ?? false }
        tray.move("old", to: "new")
        released = true
        try await eventually("uploaded under the new key") { tray.ready("new") == ["up1"] }
        XCTAssertTrue(tray.items("old").isEmpty)
    }
}
