import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// Pairing a Mac again keeps what this iPhone cached for it, drafts included; unpairing a Mac, or pairing the Mac an old
/// record turned out to be, deletes that record's cache.
@MainActor
final class PairAgainTests: XCTestCase {
    private let keychain = SharedKeychain.shared
    private let ids = ["pair-again-a", "pair-again-b"]
    private var saved: [String: Data] = [:]
    private var accounts: [String] { ["mac", "macs", "revoke"] + ids.flatMap { ["token.\($0)", "secret.\($0)", "pushKey.\($0)"] } }
    private var roots: [AppRoot] = []

    override func setUp() async throws {
        for account in accounts {
            if let data = keychain.data(account) { saved[account] = data }
            keychain.set(nil, for: account)
        }
    }

    override func tearDown() async throws {
        for root in roots { for mac in root.macs { mac.link?.stop() } }
        try await drainCache()
        for id in ids { if let url = StateCache.url(id) { try? FileManager.default.removeItem(at: url) } }
        for account in accounts { keychain.set(saved[account], for: account) }
    }

    /// A Mac no pairing on this simulator has a token for: its link reaches nothing.
    private func mac(_ id: String) -> PairedMac {
        PairedMac(endpoint: Endpoint(macID: id, baseURL: URL(string: "https://100.64.0.12:47800") ?? URL(filePath: "/"), serverKeyHash: "k",
                                     name: "Studio"),
                  deviceID: "d", deviceName: "iPhone")
    }

    private func root() -> AppRoot {
        let root = AppRoot(arguments: [])
        roots.append(root)
        return root
    }

    private func model(_ id: String, in root: AppRoot) throws -> AppModel {
        try XCTUnwrap(root.macs.first { $0.macID == id })
    }

    /// A session with one cached message and a draft, written as the link's own save leaves it.
    private func cacheSomething(on model: AppModel) throws {
        model.sessions.replace([RemoteSession(id: "s", agent: .claude, title: "s", project: "side-a", status: .working, statusAt: 1)], finished: [:])
        model.transcripts.set([TranscriptMessage(seq: 0, uuid: "0", role: .assistant, at: 0, text: "kept")], hasEarlier: false, for: "s")
        model.transcripts.drafts["s"] = "half a thought"
        let url = try XCTUnwrap(StateCache.url(model.macID))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(model.cache(finished: [:])).write(to: url)
    }

    private func cached(_ id: String) -> Bool {
        StateCache.url(id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// The cache's queue is serial: once a save queued now has landed, every save and delete queued before it has run.
    private func drainCache() async throws {
        let marker = "pair-again-drained"
        StateCache(sessions: [], finished: [:], accounts: [], transcripts: [:], savedAt: .now).save(marker)
        try await eventually("the cache's queue drains") { cached(marker) }
        if let url = StateCache.url(marker) { try? FileManager.default.removeItem(at: url) }
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    func testPairingAMacAgainKeepsItsDraftAndCachedTranscript() async throws {
        let root = root()
        root.paired(mac("pair-again-a"))
        let before = try model("pair-again-a", in: root)
        try cacheSomething(on: before)

        root.paired(mac("pair-again-a"))
        let after = try model("pair-again-a", in: root)
        try await eventually("the replacement reads its cache") { after.transcripts.messages["s"] != nil }
        XCTAssertFalse(after === before, "pairing again builds a new model")
        XCTAssertEqual(after.transcripts.drafts["s"], "half a thought")
        XCTAssertEqual(after.transcripts.messages["s"]?.map(\.text), ["kept"])

        // Nothing deletes the file behind the new model, so a relaunch before its next save still has them.
        try await drainCache()
        let cached = await StateCache.load("pair-again-a")
        let file = try XCTUnwrap(cached)
        XCTAssertEqual(file.drafts, ["s": "half a thought"])
        XCTAssertEqual(file.transcripts["s"]?.map(\.text), ["kept"])
    }

    func testUnpairingAMacDeletesItsCache() async throws {
        let root = root()
        root.paired(mac("pair-again-a"))
        try cacheSomething(on: try model("pair-again-a", in: root))

        root.forget("pair-again-a")
        XCTAssertFalse(root.macs.contains { $0.macID == "pair-again-a" })
        try await eventually("its cache is deleted") { !cached("pair-again-a") }
    }

    /// The record paired as A turns out to answer as B: pairing B drops A's record, and A's cache with it.
    func testPairingTheMacAnOldRecordAnswersAsDeletesThatRecordsCache() async throws {
        let root = root()
        root.paired(mac("pair-again-a"))
        let stale = try model("pair-again-a", in: root)
        var state = RemoteState()
        state.hello = Hello(app: "1", build: 1, mac: MacInfo(id: "pair-again-b", name: "Studio"), capabilities: [], epoch: "e", serverTime: 0,
                            endpoints: Endpoints(tailnet: "x"), keyID: "k")
        stale.tools.apply(state)
        XCTAssertEqual(stale.tools.answersAs, "pair-again-b")
        try cacheSomething(on: stale)

        root.paired(mac("pair-again-b"))
        XCTAssertEqual(root.macs.map(\.macID), ["pair-again-b"])
        try await eventually("the old record's cache is deleted") { !cached("pair-again-a") }
    }

    /// The Mac just paired comes to the front, not whichever Mac is last in the list.
    func testPairingAMacAgainForegroundsThatMacOnly() throws {
        let root = root()
        root.paired(mac("pair-again-a"))
        root.paired(mac("pair-again-b"))
        let other = try XCTUnwrap(try model("pair-again-b", in: root).link)
        other.setForeground(false)

        root.paired(mac("pair-again-a"))
        XCTAssertEqual(root.macs.map(\.macID), ["pair-again-a", "pair-again-b"])
        XCTAssertFalse(other.flights.inFront, "another Mac stays where it was")
        XCTAssertTrue(try XCTUnwrap(try model("pair-again-a", in: root).link).flights.inFront)
    }
}
