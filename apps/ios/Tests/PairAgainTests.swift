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
        defer { for account in accounts { keychain.set(saved[account], for: account) } }
        for root in roots { for mac in root.macs { mac.link?.stop() } }
        try await drainCache()
        for id in ids {
            try removeCache(id)
            MacNicknames.set(nil, for: id)
            MacTags.forget(mac: id)
        }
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

    private func removeCache(_ id: String) throws {
        guard let url = StateCache.url(id), cached(id) else { return }
        try FileManager.default.removeItem(at: url)
    }

    private func cached(_ id: String) -> Bool {
        StateCache.url(id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// The cache's queue is serial: once a save queued now has landed, every save and delete queued before it has run.
    private func drainCache() async throws {
        let marker = "pair-again-drained"
        StateCache(sessions: [], finished: [:], accounts: [], transcripts: [:], savedAt: .now).save(marker)
        try await eventually("the cache's queue drains") { cached(marker) }
        try removeCache(marker)
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("never: \(what)")
    }

    func testPairingAMacAgainKeepsItsDraftAndCachedTranscript() async throws {
        let root = root()
        root.paired(mac("pair-again-a"))
        let before = try model("pair-again-a", in: root)
        try cacheSomething(on: before)

        before.mac.rename("Work", macID: "pair-again-a")
        root.paired(mac("pair-again-a"))
        let after = try model("pair-again-a", in: root)
        XCTAssertEqual(after.mac.name, "Work")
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

    /// A Linux computer has no Pair iPhone button to click, and isn't "your Mac".
    func testPairingTalksAboutTheComputerItIs() async {
        func title(_ code: ErrorCode, _ host: HostOS) async -> String {
            await PairingFailure(RemoteFailure(status: 400, error: APIError(code: code, message: "")), macName: "build-box", host: host).title
        }
        let refusals: [ErrorCode] = [.noPairing, .badCode, .confirmTimeout, .upgradeClient, .upgradeMac]
        for code in refusals {
            let said = await title(code, .linux)
            XCTAssertFalse(said.contains("Mac") || said.contains("click"), said)
        }
        let onLinux = await title(.noPairing, .linux), onMac = await title(.noPairing, .macos)
        XCTAssertEqual(onLinux, "On build-box, run “sidead pair”, then scan the new code.")
        XCTAssertEqual(onMac, "Click Pair iPhone on your Mac, then scan the new code.")
        let lost = await PairingFailure(URLError(.timedOut), macName: "build-box", host: .linux).title
        XCTAssertEqual(lost, "Couldn't reach build-box. Check that its firewall allows Side A.")
        XCTAssertFalse(LensCopy.hint([.macos]).contains("sidead"))
        XCTAssertTrue(LensCopy.hint([.macos, .linux]).contains("“sidead pair”"))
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
        MacNicknames.set("Work", for: "pair-again-a")
        MacTags.setColor(.green, for: "pair-again-a")

        root.paired(mac("pair-again-b"))
        XCTAssertEqual(root.macs.map(\.macID), ["pair-again-b"])
        XCTAssertEqual(try model("pair-again-b", in: root).mac.name, "Work", "the name it was given stays")
        XCTAssertEqual(try model("pair-again-b", in: root).mac.tagColor, .green)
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

    private func model() -> AppModel {
        AppModel(mac: MacConnection(name: "Mac", state: .connecting, lastSeen: .now), sessions: SessionsStore([]),
                 requests: RequestsStore([]), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                 history: HistoryStore([]), isDemo: false, paired: true)
    }

    func testADraftSurvivesTheCacheRoundTrip() throws {
        let before = model()
        before.transcripts.drafts["a"] = "half a thought"
        before.transcripts.drafts["b"] = "   "
        let cache = before.cache(finished: [:])
        XCTAssertEqual(cache.drafts, ["a": "half a thought"], "a blank field isn't a draft")

        let after = model()
        after.restore(try JSONDecoder().decode(StateCache.self, from: JSONEncoder().encode(cache)))
        XCTAssertEqual(after.transcripts.drafts["a"], "half a thought")
        XCTAssertNil(after.transcripts.drafts["b"])
    }

    func testACacheFromBeforeDraftsStillLoads() throws {
        let old = #"{"sessions":[],"finished":{},"accounts":[],"transcripts":{},"savedAt":0}"#
        let cache = try JSONDecoder().decode(StateCache.self, from: Data(old.utf8))
        XCTAssertNil(cache.drafts)
        let live = model()
        live.transcripts.drafts["a"] = "typed since"
        live.restore(cache)
        XCTAssertEqual(live.transcripts.drafts["a"], "typed since")
    }

    func testARestoredDraftNeverReplacesWhatIsBeingTyped() {
        let live = model()
        live.transcripts.drafts["a"] = "new"
        var cache = live.cache(finished: [:])
        cache.drafts = ["a": "old", "b": "kept"]
        live.restore(cache)
        XCTAssertEqual(live.transcripts.drafts["a"], "new")
        XCTAssertEqual(live.transcripts.drafts["b"], "kept")
    }

    private func session(_ id: String, at: Timestamp) -> RemoteSession {
        RemoteSession(id: id, agent: .claude, title: id, project: "side-a", status: .working, statusAt: at)
    }

    private func messages(_ range: Range<Int>) -> [TranscriptMessage] {
        range.map { TranscriptMessage(seq: $0, uuid: "\($0)", role: .assistant, at: 0, text: "m\($0)") }
    }

    func testKeepsTheNewestPageOfTheMostRecentSessions() throws {
        let live = model()
        let sessions = (0..<20).map { session("s\($0)", at: Timestamp($0)) }
        live.sessions.replace(sessions, finished: [:])
        for session in sessions { live.transcripts.set(messages(0..<100), hasEarlier: false, for: session.id) }
        let cache = live.cache(finished: [:])
        XCTAssertEqual(cache.transcripts.count, StateCache.keptTranscripts)
        XCTAssertNotNil(cache.transcripts["s19"])
        XCTAssertNil(cache.transcripts["s0"])
        XCTAssertEqual(cache.transcripts["s19"]?.map(\.seq), Array(40..<100))

        let decoded = try JSONDecoder().decode(StateCache.self, from: JSONEncoder().encode(cache))
        let restored = model()
        restored.restore(decoded)
        XCTAssertEqual(restored.sessions.sessions.count, 20)
        XCTAssertEqual(restored.transcripts.messages["s19"]?.first?.seq, 40)
        XCTAssertEqual(restored.transcripts.earlier["s19"], 40)
        XCTAssertTrue(restored.requests.open.isEmpty)
    }

    func testAPairingSavedBeforeHostsSaidIsAMacAndKeepsItsKindThroughAHello() throws {
        let old = Endpoint(macID: "m", baseURL: try XCTUnwrap(URL(string: "https://100.1.2.3:47800")), serverKeyHash: "k", name: "Studio")
        XCTAssertNil(old.os)
        XCTAssertEqual(old.kind, .macos)
        let saved = try JSONEncoder().encode(old)
        XCTAssertEqual(try JSONDecoder().decode(Endpoint.self, from: saved), old)
        XCTAssertEqual(old.updated(os: nil), old)
        let linux = old.updated(os: .linux)
        XCTAssertEqual(linux.kind, .linux)
        XCTAssertEqual(linux.updated(os: nil).kind, .linux)
        XCTAssertEqual(try JSONDecoder().decode(Endpoint.self, from: JSONEncoder().encode(linux)).os, .linux)
        XCTAssertEqual(linux.updated(with: Endpoints(tailnet: "100.9.9.9:47800")).os, .linux)
    }

    func testEditingAQueuedMessageKeepsTheDraftThroughLeavingAndAKill() {
        let model = AppModel.demo()
        let session = DemoData.ID.ship
        model.transcripts.drafts[session] = "and then the docs"
        let queued = QueuedReply(id: "q1", text: "Run the full check")
        model.transcripts.edit(queued, in: session)
        XCTAssertEqual(model.transcripts.drafts[session], "Run the full check", "the field holds the queued words")

        // Leaving the session: a composer opened on it again is still editing, with the draft set aside.
        XCTAssertEqual(model.transcripts.editing[session]?.reply, queued)

        // Killed while editing: what's kept for next time is the draft, never the queued words to send twice.
        let cache = model.cache(finished: [:])
        XCTAssertEqual(cache.drafts?[session], "and then the docs")
        let relaunched = AppModel.demo()
        relaunched.transcripts.drafts[session] = nil
        relaunched.restore(cache)
        XCTAssertEqual(relaunched.transcripts.drafts[session], "and then the docs")
        XCTAssertNil(relaunched.transcripts.editing[session])

        // Editing another while one is open keeps the first draft; Cancel puts it back.
        model.transcripts.edit(QueuedReply(id: "q2", text: "Then open a pull request"), in: session)
        model.transcripts.stopEditing(session)
        XCTAssertEqual(model.transcripts.drafts[session], "and then the docs")
        XCTAssertNil(model.transcripts.editing[session])
    }
}
