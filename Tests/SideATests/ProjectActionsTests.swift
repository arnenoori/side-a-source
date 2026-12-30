import Foundation
@testable import SideA
import Testing

/// A project's actions come from a file an agent can write, and the question before one runs shows its command.
struct ProjectActionsTests {
    @Test func onlyACommandThatShowsWhatItIsIsOffered() throws {
        func names(_ entries: [[String: String]]) throws -> [String] {
            ProjectActions.parse(try JSONSerialization.data(withJSONObject: ["actions": entries])).map(\.name)
        }
        #expect(try names([["name": "Test", "command": "swift test"], ["name": "👩‍💻 Dev", "command": "npm run dev"], ["name": "Été", "command": "echo 'café'"]])
                == ["Test", "👩‍💻 Dev", "Été"])
        for hidden in ["\u{03}", "\n", "\u{1B}[2J", "\u{202E}", "\u{200B}", "\u{200D}", "\u{2028}", "\u{2029}", "\u{FEFF}", "\u{E0041}"] {
            #expect(try names([["name": "Test", "command": "swift \(hidden)test"]]).isEmpty, "\(hidden.unicodeScalars.map(\.value))")
        }
        for hidden in ["\u{03}", "\u{202E}", "\u{200B}", "\u{2028}"] {
            #expect(try names([["name": "Te\(hidden)st", "command": "swift test"]]).isEmpty, "\(hidden.unicodeScalars.map(\.value))")
        }
    }
}
