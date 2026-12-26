import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@Suite struct RequestPanelTests {
    private func request(_ tool: String, _ input: [String: Any]) throws -> IslandRequest {
        let message: [String: Any] = ["v": 1, "agent": "claude", "request": ["session_id": "one", "cwd": "/Users/you/studio", "tool_name": tool, "tool_input": input]]
        return try #require(IslandRequest(message: JSONSerialization.data(withJSONObject: message)))
    }

    private func question(_ text: String, preview: String? = nil) -> [String: Any] {
        ["question": text, "header": "Export", "multiSelect": false,
         "options": [["label": "Postgres", "description": "The main store", "preview": preview ?? ""], ["label": "SQLite", "description": "A local copy"]]]
    }

    /// The form prints each question and its options, so the panel above it must not.
    @Test(arguments: ["Which database should the export use?", String(repeating: "Which database should the export use? ", count: 20)])
    func oneQuestionIsLeftToItsForm(_ text: String) throws {
        for preview in [nil, "CREATE TABLE exports (id bigint);"] {
            let asked = try request("AskUserQuestion", ["questions": [question(text, preview: preview)]])
            #expect(asked.panelHeading == nil && asked.panelDetail == nil)
        }
    }

    @Test func severalQuestionsAreCountedAndNotRepeated() throws {
        let asked = try request("AskUserQuestion", ["questions": [question("Which database?"), question("Which format?")]])
        #expect(asked.panelHeading == "2 questions for you" && asked.panelDetail == nil)
    }

    @Test func aCommandAndAPlanKeepTheirHeadingAndBox() throws {
        let command = try request("Bash", ["command": "npm test"]), plan = try request("ExitPlanMode", ["plan": "1. Raise the retries"])
        #expect(command.panelHeading == "Run a command" && command.panelDetail == "npm test")
        #expect(plan.panelHeading == "Review the plan" && plan.panelDetail == "1. Raise the retries")
        #expect(try request("Bash", ["command": ""]).panelDetail == nil)
    }

    /// ⌘↩ allows these, so the panel shows what they change.
    @Test func anEditShowsWhatItChanges() throws {
        let edit = try request("Edit", ["file_path": "/Users/you/studio/a.sh", "old_string": "one", "new_string": "two"])
        #expect(edit.panelDetail?.hasSuffix("− one\n+ two") == true)
        let write = try request("Write", ["file_path": "/Users/you/studio/a.sh", "content": String(repeating: "echo hi\n", count: 300)])
        #expect(write.panelDetail?.contains("+ echo hi") == true && write.panelDetail?.hasSuffix("101 more lines") == true)
    }
}
