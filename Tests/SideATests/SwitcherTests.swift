import Foundation
@testable import SideA
import SideACore
import Testing

@MainActor
struct SwitcherTests {
    private func session(_ id: String, _ title: String, _ kind: Switcher.Entry.Kind = .past) -> Switcher.Entry {
        Switcher.Entry(id: id, kind: kind, title: title, fields: ["garden-app"])
    }

    private func rows(_ query: String, sessions: [Switcher.Entry] = [], store: AccountStore, folders: [String] = []) -> [Switcher.Entry] {
        let commands = store.sessions.switcherCommands(folders: folders)
        return Switcher.entries(query, running: [], past: sessions, commands: commands.map(\.entry))
    }

    @Test func actionsAreFoundWithoutThePrefixAndShowTheirShortcut() throws {
        let archive = Switcher.Entry(id: "archive", kind: .action, title: "Archive", key: "⇧⌘A")
        let found = Switcher.entries("arch", running: [], past: [session("1", "Search the archive folder")], commands: [archive])
        #expect(found.map(\.id) == ["1", "archive", "search"])

        let store = AccountStore.forTest()
        let new = try #require(rows("new sess", store: store).first)
        #expect(new.title == "New Session")
        #expect(new.key == "⌘N")
        #expect(!rows("arch", store: store).contains { $0.title == "Search index" }, "only the start of a word counts")
    }

    @Test func aSessionsExactNameComesFirst() {
        let store = AccountStore.forTest()
        #expect(rows("Use Studio", sessions: [session("1", "Use Studio")], store: store).map(\.title).prefix(2) == ["Use Studio", "Use Studio"])
        #expect(rows("Use Studio", sessions: [session("1", "Use Studio")], store: store).first?.kind == .past)
    }

    @Test func manySessionsDoNotPushTheActionsOutOfSight() throws {
        let store = AccountStore.forTest()
        let sessions = (0..<20).map { session("\($0)", "New page \($0)") }
        let found = rows("new", sessions: sessions, store: store)
        let action = try #require(found.firstIndex { $0.kind == .action })
        #expect(action == Switcher.sessionsFirst)
        #expect(found.filter { $0.kind == .past }.map(\.id) == sessions.map(\.id))
        #expect(found.last?.kind == .search)
    }

    @Test func eachKindGetsThreeRowsAtMost() {
        let store = AccountStore.forTest()
        let folders = (0..<9).map { "/Users/demo/app-\($0)" }
        for query in ["new", "use", "se", "claude", "settings", "app"] {
            let found = rows(query, store: store, folders: folders)
            #expect(found.filter { $0.kind == .action || $0.kind == .folder }.count <= Switcher.commandsShown, "\(query)")
            #expect(found.filter { $0.kind == .account }.count <= Switcher.commandsShown, "\(query)")
            #expect(found.filter { $0.kind == .setting }.count <= Switcher.commandsShown, "\(query)")
        }
        #expect(rows("s", store: store).map(\.kind) == [.search])
    }

    @Test func anAccountIsUsedFromHere() async throws {
        let store = AccountStore.forTest()
        let studio = try #require(store.config.accounts.first { $0.name == "Studio" })
        let found = try #require(rows("stud", store: store).first { $0.kind == .account })
        #expect(found.title == "Use Studio")
        store.sessions.switcherChoose(found, query: "stud", commands: store.sessions.switcherCommands(folders: []))
        #expect(await eventually { store.isActive(studio) })
        #expect(await eventually { store.sessions.desk.undo?.text == "Now using Studio" })
        #expect(rows("stud", store: store).first { $0.kind == .account }?.title == "Studio")
    }

    /// As Use does everywhere else: no line in `~/.zshrc` without a yes, and no switch that `claude` wouldn't follow.
    @Test func usingAnAccountFromHereAsksAboutTheShellLineFirst() async throws {
        let store = AccountStore.forTest()
        store.testBridge = { _ in Data(#"{"installed":true}"#.utf8) }
        store.shellSwitching = false
        var asked = 0
        store.testShellLineAnswer = { _ in asked += 1; return false }
        let studio = try #require(store.config.accounts.first { $0.name == "Studio" })
        let found = try #require(rows("stud", store: store).first { $0.kind == .account })
        store.sessions.switcherChoose(found, query: "stud", commands: store.sessions.switcherCommands(folders: []))
        #expect(await eventually { asked == 1 })
        #expect(!store.isActive(studio) && !store.shellSwitching && store.sessions.desk.undo == nil)
    }

    @Test func aCodexAccountIsNamedButNotOfferedForUse() {
        #expect(rows("side@", store: AccountStore.forTest()).first { $0.kind == .account }?.title == "Side project")
    }

    @Test func everydayWordsFindAnAction() {
        let store = AccountStore.forTest()
        #expect(rows("chat", store: store).first?.title == "New Session")
        #expect(rows("> chat", store: store).map(\.title) == ["New Session"])
    }

    /// Enter on "st", on its way to a search, must not stop the open session. "stop" typed out does.
    @Test func whatInterruptsIsTakenOnlyWhenTypedOut() {
        let stop = Switcher.Entry(id: "stop", kind: .action, title: "Stop", fields: ["interrupt"], interrupts: true)
        for query in ["st", "sto", "interrupt"] {
            let found = Switcher.entries(query, running: [], past: [], commands: [stop])
            #expect(found.map(\.id) == ["stop", "search"] && Switcher.first(query, in: found) == 1, "\(query)")
        }
        #expect(Switcher.first("stop", in: Switcher.entries("stop", running: [], past: [], commands: [stop])) == 0)
        #expect(Switcher.first("> stop", in: [stop]) == 0)
    }

    @Test func settingsAreFoundByNameAndByOtherWords() {
        let store = AccountStore.forTest()
        #expect(rows("keep awake", store: store).first?.title == "Keep awake while agents work")
        #expect(rows("caffeinate", store: store).first?.detail == "Settings › General")
        // The pane, once: its first switch has the same name.
        #expect(rows("autopilot", store: store).filter { $0.kind == .setting && $0.title == "Autopilot" }.map(\.detail) == ["Settings"])
    }

    @Test func aSessionStartsInAFolderByName() {
        let store = AccountStore.forTest()
        let commands = store.sessions.switcherCommands(folders: ["/Users/demo/side-a", "/Users/demo/garden-app"])
        let found = Switcher.entries("gard", running: [], past: [], commands: commands.map(\.entry))
        #expect(found.first?.title == "New Session in garden-app")
        store.sessions.switcherChoose(found[0], query: "gard", commands: commands)
        #expect(store.sessions.creating)
        #expect(store.sessions.desk.startFolder == "/Users/demo/garden-app")
    }

    @Test func thePrefixStillLeavesOnlyActions() {
        let store = AccountStore.forTest()
        let sessions = [session("1", "New page")]
        #expect(Set(rows(">", sessions: sessions, store: store, folders: ["/Users/demo/side-a"]).map(\.kind)) == [.action])
        #expect(rows("> new", sessions: sessions, store: store, folders: ["/Users/demo/side-a"]).map(\.title) == ["New Session", "New Session in side-a"])
    }

    @Test func nothingFoundLeavesOnlyTheWayIntoSearch() {
        #expect(rows("zzqx", sessions: [session("1", "New page")], store: AccountStore.forTest()).map(\.kind) == [.search])
    }
}
