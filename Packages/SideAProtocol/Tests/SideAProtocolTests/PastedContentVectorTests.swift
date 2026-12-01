import Foundation
import SideAProtocol
import SideAProtocolFixtures
import Testing

/// What `PastedContent.unwrapped` makes of shapes Claude Code 2.1.289 to 2.1.332 write, with made-up words. The bridge's
/// `unwrap_pastes` is a copy of it in Python and `bridge/tests/test_pasted.py` reads the same files, so the two can't
/// drift: a new case goes in a new `PastedContentVector.<name>` file, which both sides then read.
struct PastedContentVector: Codable {
    struct Case: Codable {
        let name: String
        let logged: String
        let truncated: Bool
        let shown: String
    }

    let cases: [Case]
}

private let vectors = Fixtures.names().filter { $0.hasPrefix("PastedContentVector.") }

@Test func everyVectorFileIsRead() {
    #expect(vectors == ["PastedContentVector.cases", "PastedContentVector.crlf"])
}

@Test(arguments: vectors)
func pastesUnwrapAsTheSharedCasesSay(_ name: String) throws {
    let vector = try JSONDecoder().decode(PastedContentVector.self, from: Fixtures.data(name))
    #expect(!vector.cases.isEmpty)
    for item in vector.cases {
        #expect(PastedContent.unwrapped(item.logged, truncated: item.truncated) == item.shown, "\(item.name)")
    }
}
