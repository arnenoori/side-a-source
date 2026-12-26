import Foundation
import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

@MainActor
final class MacDrawerTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        suites.removeAll()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "test.macdrawer.\(UUID().uuidString)"
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    func testMacTagsPersistTrimCapAndForget() throws {
        let defaults = try makeDefaults()
        XCTAssertNil(MacTags.color(for: "m1", in: defaults))
        XCTAssertNil(MacTags.label(for: "m1", in: defaults))

        MacTags.setColor(.indigo, for: "m1", in: defaults)
        MacTags.setLabel("  Work  ", for: "m1", in: defaults)
        XCTAssertEqual(MacTags.color(for: "m1", in: defaults), .indigo)
        XCTAssertEqual(MacTags.label(for: "m1", in: defaults), "Work")

        let long = String(repeating: "a", count: 40)
        MacTags.setLabel(long, for: "m1", in: defaults)
        XCTAssertEqual(MacTags.label(for: "m1", in: defaults)?.count, MacTags.maxLabelLength)

        MacTags.setLabel("   ", for: "m1", in: defaults)
        XCTAssertNil(MacTags.label(for: "m1", in: defaults))

        MacTags.setLabel("Server", for: "m1", in: defaults)
        MacTags.forget(mac: "m1", in: defaults)
        XCTAssertNil(MacTags.color(for: "m1", in: defaults))
        XCTAssertNil(MacTags.label(for: "m1", in: defaults))
    }

    func testMacConnectionRenameAndTagsRespectPersistAndReportedName() throws {
        let defaults = try makeDefaults()
        let mac = MacConnection(name: "Alex's MacBook Pro", state: .live, lastSeen: .now)
        XCTAssertFalse(mac.isNicknamed)

        mac.rename("Work Laptop", macID: "m1", persist: true, in: defaults)
        XCTAssertEqual(mac.name, "Work Laptop")
        XCTAssertTrue(mac.isNicknamed)
        XCTAssertEqual(MacNicknames.nickname(for: "m1", in: defaults), "Work Laptop")

        // Setting the nickname back to the reported name clears the nickname override.
        mac.rename("Alex's MacBook Pro", macID: "m1", persist: true, in: defaults)
        XCTAssertEqual(mac.name, "Alex's MacBook Pro")
        XCTAssertFalse(mac.isNicknamed)
        XCTAssertNil(MacNicknames.nickname(for: "m1", in: defaults))

        // Demo edits stay in memory without writing to defaults.
        mac.rename("Demo Name", macID: "demo", persist: false, in: defaults)
        mac.setTagColor(.orange, macID: "demo", persist: false, in: defaults)
        mac.setTagLabel("Lab", macID: "demo", persist: false, in: defaults)
        XCTAssertEqual(mac.name, "Demo Name")
        XCTAssertEqual(mac.tagColor, .orange)
        XCTAssertEqual(mac.tagLabel, "Lab")
        XCTAssertNil(MacNicknames.nickname(for: "demo", in: defaults))
        XCTAssertNil(MacTags.color(for: "demo", in: defaults))
        XCTAssertNil(MacTags.label(for: "demo", in: defaults))
    }

    /// What the editor's fields end up saving, for a computer that calls itself "Alex's MacBook Pro".
    private func saved(_ mac: MacConnection, _ edit: (inout MacNameDraft) -> Void) throws -> String? {
        let defaults = try makeDefaults()
        MacNicknames.set(mac.nickname, for: "m1", in: defaults)
        var draft = MacNameDraft(mac)
        edit(&draft)
        draft.shorten(own: mac.reportedName)
        mac.apply(draft, macID: "m1", in: defaults)
        XCTAssertEqual(mac.nickname, MacNicknames.nickname(for: "m1", in: defaults))
        return mac.nickname
    }

    func testTheNameEditorSavesANameAndGoesBackToTheComputersOwn() throws {
        let own = "Alex's MacBook Pro"
        let mac = MacConnection(name: own, state: .live, lastSeen: .now)
        XCTAssertNil(MacNameDraft(mac).offer(own: own), "nothing to go back to")

        XCTAssertEqual(try saved(mac) { $0.text = "  Work " }, "Work")
        XCTAssertEqual(MacNameDraft(mac).offer(own: own), own)
        XCTAssertNil(try saved(mac) { $0.text = own })
        XCTAssertEqual(mac.name, own)

        XCTAssertEqual(try saved(mac) { $0.text = "Work" }, "Work")
        XCTAssertNil(try saved(mac) { $0.text = "" }, "an empty field is the computer's own name")
        XCTAssertEqual(mac.name, own)
    }

    func testANameStopsAtFortyCharactersButTheComputersOwnStaysWhole() throws {
        let own = String(repeating: "o", count: 60)
        let mac = MacConnection(name: own, nickname: "Work", state: .live, lastSeen: .now)
        XCTAssertNil(try saved(mac) { $0.text = own }, "a cut copy of its own name would be a nickname")
        XCTAssertEqual(mac.name, own)
        XCTAssertEqual(try saved(mac) { $0.text = String(repeating: "w", count: 60) }?.count, MacNameDraft.longest)

        mac.nickname = String(repeating: "n", count: 48)
        XCTAssertEqual(try saved(mac) { $0.color = .blue }?.count, 48, "a long name given before stays when only the color changes")
    }

    /// The computer takes a new name while the editor is open on its old one: the untouched field mustn't pin the old name.
    func testAnUntouchedNameFieldNeverPinsTheOldName() throws {
        let mac = MacConnection(name: "MacBook Pro", state: .live, lastSeen: .now)
        XCTAssertNil(try saved(mac) { draft in
            mac.reportedName = "Studio"
            draft.color = .blue
        })
        XCTAssertEqual(mac.name, "Studio")
        XCTAssertEqual(mac.tagColor, .blue)
    }

    func testMacPanelOrdersOnlineAndConnectingBeforeOfflinePreservingGroupOrder() {
        let asleep = makeModel(id: "m1", state: .offline(.macAsleep))
        let live = makeModel(id: "m2", state: .live)
        let unreachable = makeModel(id: "m3", state: .offline(.macUnreachable))
        let connecting = makeModel(id: "m4", state: .connecting)
        let reconnecting = makeModel(id: "m5", state: .reconnecting(since: .now))

        let ordered = MacPanel.ordered([asleep, live, unreachable, connecting, reconnecting])
        XCTAssertEqual(ordered.map(\.macID), ["m2", "m4", "m5", "m1", "m3"])
    }

    func testMacActivityIncludesReadyAndIdleCounts() {
        let a = MacActivity(working: 2, needsYou: 1, ready: 3, idle: 4)
        XCTAssertFalse(a.isEmpty)
        XCTAssertEqual(a.text, "2 working · 1 needs you · 3 ready · 4 idle")
        XCTAssertEqual(a.spoken, "2 working, 1 needs you, 3 ready, 4 idle")

        let quiet = MacActivity(working: 0, needsYou: 0, ready: 2, idle: 0)
        XCTAssertFalse(quiet.isEmpty)
        XCTAssertEqual(quiet.text, "2 ready")

        let empty = MacActivity(working: 0, needsYou: 0, ready: 0, idle: 0)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.text, "")

        let combined = a + quiet
        XCTAssertEqual(combined, MacActivity(working: 2, needsYou: 1, ready: 5, idle: 4))
    }

    func testIdentitySubtitleShowsOnlyWhenInformative() {
        let plainMac = MacConnection(name: "Alex's MacBook Pro", state: .live, lastSeen: .now)
        XCTAssertNil(MacCardStatus.identitySubtitle(for: plainMac, mixedOS: false))
        XCTAssertEqual(MacCardStatus.identitySubtitle(for: plainMac, mixedOS: true), "macOS")

        let nicknamedMac = MacConnection(name: "Alex's MacBook Pro", nickname: "Work Laptop", state: .live, lastSeen: .now)
        XCTAssertEqual(MacCardStatus.identitySubtitle(for: nicknamedMac, mixedOS: false), "Alex's MacBook Pro")
        XCTAssertEqual(MacCardStatus.identitySubtitle(for: nicknamedMac, mixedOS: true), "Alex's MacBook Pro · macOS")

        let linuxBox = MacConnection(name: "build-box", state: .live, lastSeen: .now)
        linuxBox.kind = .linux
        XCTAssertEqual(MacCardStatus.identitySubtitle(for: linuxBox, mixedOS: false), "Linux")
        linuxBox.nickname = "Build Server"
        XCTAssertEqual(MacCardStatus.identitySubtitle(for: linuxBox, mixedOS: true), "build-box · Linux")
    }

    func testNewSessionHostTitleAppendsTagLabel() {
        let mac = MacConnection(name: "Alex's MacBook Pro", state: .live, lastSeen: .now)
        XCTAssertEqual(NewSessionOptions.hostTitle(mac), "Alex's MacBook Pro")
        mac.tagLabel = "Work"
        XCTAssertEqual(NewSessionOptions.hostTitle(mac), "Alex's MacBook Pro · Work")
    }

    func testMacsMenuSummaryUsesRepresentativeMacAndHandlesEmptyVisible() {
        let empty = MacsMenu.summary(of: [])
        XCTAssertEqual(empty.state, .connecting)
        XCTAssertNil(empty.tried)

        let offlineA = makeModel(id: "a", state: .offline(.macUnreachable))
        let liveB = makeModel(id: "b", state: .live)
        liveB.mac.noteTried(now: Date(timeIntervalSince1970: 500))

        // Mac B's Try Now timestamp must not bleed onto Mac A's offline summary.
        let summary = MacsMenu.summary(of: [liveB, offlineA])
        XCTAssertEqual(summary.state, .offline(.macUnreachable))
        XCTAssertNil(summary.tried)
    }

    /// What left the computer's page is in Test Connection and its report: which computer, where, its version and its key.
    func testTheConnectionReportSaysWhichComputerItIs() {
        let endpoint = Endpoint(macID: "report-mac", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"),
                                serverKeyHash: "abcdefghijkl", name: "MacBook Pro")
        let mac = PairedMac(endpoint: endpoint, deviceID: "secret-device", deviceName: "iPhone")
        let hello = Hello(app: "0.6.0", build: 612, mac: MacInfo(id: "report-mac", name: "MacBook Pro"), capabilities: [], epoch: "e", serverTime: 0,
                          endpoints: Endpoints(tailnet: "x"), keyID: "k")
        XCTAssertEqual(ConnectionTest(mac: mac).about, "100.64.0.9 · key abcdefgh…")
        MacNicknames.set("Work", for: "report-mac")
        defer { MacNicknames.set(nil, for: "report-mac") }
        let test = ConnectionTest(mac: mac, hello: hello)
        XCTAssertEqual(test.about, "Calls itself MacBook Pro · Side A 0.6.0 (612) · protocol 1 · 100.64.0.9 · key abcdefgh…")
        XCTAssertTrue(test.report.contains("\nMac Work · \(test.about)\n"), test.report)
        XCTAssertFalse(test.report.contains("secret-device"))
        XCTAssertFalse(test.report.contains("abcdefghi"), "only the start of the key's hash")
    }

    func testAComputerOffForADayDoesntMarkEveryOne() {
        let now = Date.now, live = makeModel(id: "a", state: .live)
        for state in [MacConnection.State.offline(.macUnreachable), .offline(.macAsleep), .reconnecting(since: now), .connecting] {
            let gone = makeModel(id: "b", state: state, lastSeen: now.addingTimeInterval(-2 * 86_400))
            XCTAssertEqual(MacsMenu.summary(of: [gone, live], now: now).state, .live, "\(state)")
            XCTAssertEqual(MacsMenu.summary(of: [gone], now: now).state, state, "nothing else is live")
            let justLeft = makeModel(id: "c", state: state, lastSeen: now.addingTimeInterval(-600))
            XCTAssertEqual(MacsMenu.summary(of: [gone, live, justLeft], now: now).state, state)
        }
        for reason in [MacConnection.Offline.revoked, .keyChanged, .notResponding, .incompatible(installed: nil)] {
            let stuck = makeModel(id: "b", state: .offline(reason), lastSeen: now.addingTimeInterval(-2 * 86_400))
            XCTAssertEqual(MacsMenu.summary(of: [live, stuck], now: now).state, .offline(reason), "waiting never mends it")
        }
    }

    func testLeavingTheAppDoesntMakeAnAbsentComputerLookSeen() {
        let seen = Date.now.addingTimeInterval(-3 * 86_400)
        let next = makeModel(id: "a", state: .connecting)
        next.restore(makeModel(id: "a", state: .offline(.macUnreachable), lastSeen: seen).cache(finished: [:]))
        XCTAssertEqual(next.mac.lastSeen, seen)
        next.restore(makeModel(id: "a", state: .live, lastSeen: seen).cache(finished: [:]))
        XCTAssertGreaterThan(next.mac.lastSeen, Date.now.addingTimeInterval(-60), "a live one is seen up to the moment the app is left")
    }

    func testComingBackToTheAppDoesntMakeAComputerLookSeen() {
        let mac = makeModel(id: "a", state: .live).mac
        let heard = Date.now.addingTimeInterval(-3 * 86_400)
        var remote = RemoteState()
        remote.connection = .live(since: 1)
        remote.heardAt = heard.timeIntervalSince1970
        mac.apply(remote, name: "a")
        XCTAssertEqual(mac.lastSeen.timeIntervalSince(heard), 0, accuracy: 1)
    }

    private func makeModel(id: String, state: MacConnection.State, lastSeen: Date = .now) -> AppModel {
        AppModel(mac: MacConnection(name: id, state: state, lastSeen: lastSeen),
                 sessions: SessionsStore([], macID: id), requests: RequestsStore([]), transcripts: TranscriptStore([:]),
                 accounts: AccountsStore([]), history: HistoryStore([]), mode: .demo(id: id))
    }
}
