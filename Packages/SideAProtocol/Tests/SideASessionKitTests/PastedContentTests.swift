import Foundation
import SideAProtocol
@testable import SideASessionKit
import Testing

// How a paste unwraps is the shared case table's (SideAProtocolTests/PastedContentVectorTests); this is which rows it
// applies to.

@Test func onlyAUsersRowIsUnwrapped() {
    let logged = "<pasted_content id=\"d05e\">\nhello\nthere\n</pasted_content id=\"d05e\">"
    #expect(TranscriptMessage(seq: 0, uuid: "u", role: .user, text: logged).shownText == "hello\nthere")
    // Claude quoting a transcript keeps its words.
    #expect(TranscriptMessage(seq: 1, uuid: "a", role: .assistant, text: logged).shownText == logged)
    #expect(TranscriptMessage(seq: 2, uuid: "t", role: .tools).shownText == nil)
}
