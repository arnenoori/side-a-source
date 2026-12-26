import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@MainActor struct ReviewCommentsTests {
    private func comment(_ text: String, line: Int = 3) -> DiffComment {
        DiffComment(id: UUID(), scope: "turn", path: "Sources/Login.swift", line: line, removed: false, quote: "let retries = 0", text: text)
    }

    /// demo-1 works in a terminal Side A reaches through its hook, so its message field is there.
    private func reachable() -> AccountStore {
        let store = AccountStore.forTest()
        store.sessions.live = SessionStore.demoLive
        store.island.installed[.claude] = true
        return store
    }

    @Test func commentsJoinTheDraftOnceAndLeaveTheChanges() throws {
        let store = reachable(), model = store.sessions
        model.drafts["demo-1"] = "Before you go on"
        model.desk.comments["demo-1"] = [comment("Why zero?"), comment("Name this", line: 9)]
        model.desk.comments["demo-2"] = [comment("Another session's")]
        let focus = model.desk.composerFocus

        model.addComments(toMessageOf: "demo-1")

        let draft = try #require(model.drafts["demo-1"])
        #expect(draft.hasPrefix("Before you go on\n\n"))
        #expect(draft.contains("Why zero?") && draft.contains("Name this"))
        #expect(model.desk.comments["demo-1"] == nil)
        #expect(model.desk.comments["demo-2"]?.count == 1)
        #expect(model.desk.composerFocus == focus + 1)

        model.addComments(toMessageOf: "demo-1")
        #expect(model.drafts["demo-1"] == draft)
    }

    /// A request takes the message field's place: comments added then would leave the changes for a field nobody sees.
    @Test func commentsStayWhileARequestHasTheMessageFieldsPlace() throws {
        let store = reachable(), model = store.sessions
        model.desk.comments["demo-1"] = [comment("Why zero?")]
        let request = Data(#"{"v":1,"agent":"claude","request":{"tool_name":"Bash","tool_input":{"command":"npm test"},"session_id":"demo-1"}}"#.utf8)
        store.island.add(try #require(IslandRequest(message: request)), account: nil) { _ in }
        #expect(model.commentsWait("demo-1") != nil)
        model.addComments(toMessageOf: "demo-1")
        #expect(model.desk.comments["demo-1"]?.count == 1)
        #expect((model.drafts["demo-1"] ?? "").isEmpty)
    }

    /// Connect has that place too, though Side A could pass the session a note.
    @Test func commentsStayWhileConnectHasTheMessageFieldsPlace() throws {
        let store = reachable(), model = store.sessions
        let asking = LiveSession(pid: 99_990_001, sessionID: "one", name: nil, title: "Fix the login test", cost: nil, cwd: "/Users/you/studio", status: .waiting,
                                 waitingFor: "permission prompt", since: 100, agent: "claude")
        model.live = [asking]
        model.desk.comments["one"] = [comment("Why zero?")]
        store.island.connectedAt[.claude] = 200
        #expect(model.connection(asking) == .next(.claude))
        model.addComments(toMessageOf: "one")
        #expect(model.desk.comments["one"]?.count == 1 && (model.drafts["one"] ?? "").isEmpty)

        store.island.installed[.claude] = false
        #expect(model.commentsWait("one") == "Answer its request first")
    }

    @Test func commentsSurviveAQuitAndGoOnceAdded() throws {
        let root = TestRoots.make(), day = 86_400.0
        let first = comment("Why zero?"), old = comment("From last month")
        let before = ReviewComments(root: root)
        before.write(["b": [old]], now: 1_000)
        before.write(["a": [first], "b": [old]], now: 1_000 + 20 * day)

        let after = ReviewComments(root: root)
        #expect(after.load(now: 1_000 + 21 * day) == ["a": [first], "b": [old]])
        // The other session's newer comment didn't make this one young again.
        #expect(ReviewComments(root: root).load(now: 1_000 + 31 * day) == ["a": [first]])

        after.write([:])
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(ReviewComments.file).path))
        try PrivateFile.write(data: Data("not json".utf8), to: root.appendingPathComponent(ReviewComments.file))
        #expect(ReviewComments(root: root).load().isEmpty)
    }
}
