import Foundation
import SideAProtocol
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

    private func makeModel(id: String, state: MacConnection.State) -> AppModel {
        AppModel(mac: MacConnection(name: id, state: state, lastSeen: .now),
                 sessions: SessionsStore([], macID: id), requests: RequestsStore([]), transcripts: TranscriptStore([:]),
                 accounts: AccountsStore([]), history: HistoryStore([]), mode: .demo(id: id))
    }
}
