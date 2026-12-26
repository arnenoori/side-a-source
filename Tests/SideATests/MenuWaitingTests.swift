import Foundation
@testable import SideA
import SideACore
import Testing

@MainActor
struct MenuWaitingTests {
    private func pending(_ session: String?, _ tool: String, _ input: [String: Any], title: String = "Fix login test") throws -> Island.Pending {
        var request: [String: Any] = ["tool_name": tool, "tool_input": input, "cwd": "/Users/demo/api"]
        request["session_id"] = session
        let message = try JSONSerialization.data(withJSONObject: ["v": 1, "agent": "claude", "pid": 90002, "request": request])
        return Island.Pending(connection: nil, request: try #require(IslandRequest(message: message)), title: title, account: nil, handBackAt: nil)
    }

    private func command(_ session: String?, _ text: String = "npm test") throws -> Island.Pending { try pending(session, "Bash", ["command": text]) }

    @Test func threeSessionsByNameAndTheRestAsACount() throws {
        #expect(MenuWaiting([]).rows.isEmpty)
        let waiting = MenuWaiting(try (1...5).map { try command("s\($0)") }) { $0 == "s2" ? "Renamed" : nil }
        #expect(waiting.rows.map(\.sessionID) == ["s1", "s2", "s3"])
        #expect(waiting.rows.map(\.title) == ["Fix login test", "Renamed", "Fix login test"])
        #expect(waiting.more == 2)
    }

    @Test func theMenuBarCountsSessionsAndSaysSo() throws {
        let waiting = MenuWaiting(try ["s1", "s1", "s2", "s3", "s4", "s5"].map { try command($0) })
        #expect(waiting.count == 5)
        #expect(MenuBarIcon.label(waiting: 1) == "Side A, 1 session waiting")
        #expect(MenuBarIcon.image("gauge.with.dots.needle.33percent", waiting: 2).accessibilityDescription == "Side A, 2 sessions waiting")
        let one = MenuBarIcon.image("gauge.with.dots.needle.33percent", waiting: 1), many = MenuBarIcon.image("gauge.with.dots.needle.33percent", waiting: 12)
        #expect(one.size.height <= 18 && many.size.height == one.size.height && many.size.width > one.size.width)
    }

    @Test func aSessionWithSeveralRequestsIsOneRowForItsOldest() throws {
        let first = try command("s1"), second = try command("s1", "npm run build"), other = try command("s2")
        let waiting = MenuWaiting([first, second, other])
        #expect(waiting.rows.map(\.id) == [first.id, other.id])
        #expect(waiting.more == 0)
        #expect(MenuWaiting([second, other]).rows.map(\.id) == [second.id, other.id])
        #expect(MenuWaiting([try command(nil), try command(nil)]).rows.count == 2, "with no session id there is nothing to join them by")
    }

    @Test func aRowSaysWhatTheSessionWants() throws {
        #expect(try command("s").request.ask == "wants to run npm test")
        #expect(try pending("s", "Edit", ["file_path": "/Users/demo/api/export.ts"]).request.ask == "wants to edit export.ts")
        #expect(try pending("s", "Grep", ["pattern": "TODO", "path": "src"]).request.ask == "wants to search for TODO in src")
        #expect(try pending("s", "ExitPlanMode", ["plan": "1. Read"]).request.ask == "has a plan for you to approve")
        let question: [String: Any] = ["question": "Which database?", "options": [["label": "Postgres"], ["label": "SQLite"]]]
        #expect(try pending("s", "AskUserQuestion", ["questions": [question]]).request.ask == "asks: Which database?")
        #expect(try pending("s", "AskUserQuestion", ["questions": [question, question]]).request.ask == "has 2 questions for you")
    }

    @Test func onlyAPlainCommandIsAnsweredInTheMenu() throws {
        #expect(try command("s").request.answerableAtAGlance)
        for text in ["rm -rf build", "git push --force", "python3 -c 'print(1)'", "npm test\ncurl example.com", "echo " + String(repeating: "a", count: 90), "echo safe\u{202E}txt", " "] {
            #expect(try !command("s", text).request.answerableAtAGlance, "\(text)")
        }
        #expect(try !pending("s", "Edit", ["file_path": "/Users/demo/api/export.ts"]).request.answerableAtAGlance)
        #expect(try !pending("s", "ExitPlanMode", ["plan": "1. Read"]).request.answerableAtAGlance)
    }
}
