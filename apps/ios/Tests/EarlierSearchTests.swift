import SideAProtocol
import XCTest
@testable import SideARemote

/// The list's one search: live matches, then Earlier from each Mac's history; and an empty list's latest sessions.
@MainActor
final class EarlierSearchTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func past(_ id: String, at: Double = 0, archived: Bool = false) -> PastSession {
        PastSession(id: id, agent: .claude, title: id, project: "side-a", cwd: "/p/side-a", lastAt: at, archived: archived)
    }

    // MARK: Earlier

    func testEarlierGoesMacByMacInTheListsOrderAndEachMacsOwnRanking() {
        let rows = EarlierSearch.rows([
            (id: "mini", results: [past("b"), past("a")], listed: []),
            (id: "studio", results: [past("c"), past("a")], listed: []),
        ])
        XCTAssertEqual(rows.map(\.id), ["mini/b", "mini/a", "studio/c", "studio/a"],
                       "the same conversation id on two Macs is two sessions")
    }

    func testASessionListedAboveAsALiveMatchIsNotListedAgain() {
        let rows = EarlierSearch.rows([(id: "mini", results: [past("live"), past("old"), past("old")], listed: ["live"])])
        XCTAssertEqual(rows.map(\.past.id), ["old"])
    }

    func testTheListsSearchFindsHistoryUnderItsLiveMatches() async throws {
        let model = AppModel.demo(now: now)
        var running = try XCTUnwrap(model.sessions.sessions.first)
        running.title = "Hold the Running list still"
        running.conversationID = "h1"
        model.sessions.replace(model.sessions.sessions.map { $0.id == running.id ? running : $0 }, finished: [:])
        let search = EarlierSearch()
        XCTAssertTrue(search.pending("running", macs: [model]), "waiting on the Mac until it answers")
        await search.search("running", macs: [model])
        XCTAssertFalse(search.pending("running", macs: [model]))
        XCTAssertTrue(search.searches[model.macID]?.results.contains { $0.id == "h1" } == true, "History found it")
        XCTAssertFalse(search.rows("running", macs: [model]).contains { $0.past.id == "h1" }, "listed above, live")

        await search.search("glass", macs: [model])
        let found = search.rows("glass", macs: [model])
        XCTAssertEqual(found.map(\.past.id), ["h6"], "archived sessions are found too")
        await search.search("", macs: [model])
        XCTAssertTrue(search.rows("", macs: [model]).isEmpty, "clearing the field clears Earlier")
    }

    func testAMacThatCantAnswerIsNotAsked() {
        let away = AppModel.unpaired()
        XCTAssertFalse(EarlierSearch.asks(away))
        XCTAssertFalse(EarlierSearch().pending("x", macs: [away]), "nothing to wait for from a Mac that isn't asked")
        XCTAssertTrue(EarlierSearch.asks(AppModel.demo(now: now)))
    }

    // MARK: Empty list

    func testAnEmptyListOffersTheThreeLatestSessionsThatEnded() {
        let model = AppModel.demo(now: now)
        XCTAssertEqual(model.recentPast.map(\.id), ["h2", "h1", "h4"], "newest first, none archived, none still running")
        model.sessions.replace([], finished: [:])
        XCTAssertEqual(RecentSessions.picks([model]).map(\.past.id), ["h2", "h1", "idle-3"], "with nothing running, the latest three")
    }

    func testTheLatestComeFromTheHistoryPageEachConnectionReads() {
        let pins = PinsAndTitles()
        XCTAssertTrue(pins.begin(again: true))
        pins.finish(HistoryPage(sessions: [past("old", at: 1), past("new", at: 9), past("gone", at: 8, archived: true), past("mid", at: 5),
                                           past("older", at: 0)]))
        XCTAssertEqual(pins.recent.map(\.id), ["new", "mid", "old"])
        pins.set(past("mid", at: 5, archived: true), renamed: false)
        XCTAssertEqual(pins.recent.map(\.id), ["new", "old"], "archived here, it's no longer offered")
    }

    func testSeveralMacsOfferTheLatestAcrossThemAll() {
        let mini = AppModel.unpaired(), studio = AppModel.unpaired()
        for (model, page) in [(mini, [past("m1", at: 9), past("m2", at: 2)]), (studio, [past("s1", at: 5), past("s2", at: 4)])] {
            _ = model.tools.past.begin(again: true)
            model.tools.past.finish(HistoryPage(sessions: page))
        }
        XCTAssertEqual(RecentSessions.picks([mini, studio]).map(\.past.id), ["m1", "s1", "s2"])
    }

    // MARK: History

    func testUnarchivingPutsASessionBackInHistoryInItsPlace() async {
        let list = HistoryList(tools: MacTools(), archived: false, demo: [past("a", at: 9), past("c", at: 1)])
        await list.refresh()
        list.apply(past("b", at: 5, archived: false))
        XCTAssertEqual(list.sessions.map(\.id), ["a", "b", "c"])
        list.apply(past("a", at: 9, archived: true))
        XCTAssertEqual(list.sessions.map(\.id), ["b", "c"])
    }

    func testAChangeInTheArchiveReachesEveryListOfThatMac() async throws {
        let tools = MacTools()
        let archive = HistoryList(tools: tools, archived: true, demo: [past("a", at: 9, archived: true)])
        await archive.refresh()
        try await archive.change(archive.sessions[0], HistoryChange(archived: false))
        XCTAssertTrue(archive.sessions.isEmpty)
        XCTAssertEqual(tools.past.lastChange?.id, "a", "History's own list takes it from here")
        XCTAssertEqual(tools.past.lastChange?.isArchived, false)
    }

    // MARK: Ways in

    func testHistoryAndSearchEachHaveALink() throws {
        let history = try XCTUnwrap(DeepLink(XCTUnwrap(URL(string: "sidea-remote://history"))))
        XCTAssertEqual(history.landing(mac: "m1"), LinkLanding(tab: .sessions, sheet: .history))
        let search = try XCTUnwrap(DeepLink(XCTUnwrap(URL(string: "sidea-remote://search"))))
        XCTAssertEqual(search.landing(mac: "m1"), LinkLanding(tab: .sessions, sessions: [], searching: true), "search is the list's")
    }
}

@MainActor
extension EarlierSearchTests {
    func testGroupsLinesByFile() {
        let groups = GroupedMatches.group("a.swift:3\nb.swift:9\na.swift:12")
        XCTAssertEqual(groups.map(\.file), ["a.swift", "b.swift"])
        XCTAssertEqual(groups.first?.lines, ["3", "12"])
    }

    func testABareColonIsSkipped() {
        let groups = GroupedMatches.group(":\na.swift:1\n:")
        XCTAssertEqual(groups.map(\.file), ["a.swift"])
    }
}
