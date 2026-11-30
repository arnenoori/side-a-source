import Foundation
import SideAProtocol
@testable import SideASessionKit
import Testing

// Shapes from Claude Code 2.1.289 to 2.1.332 transcripts, with made-up words.

private let reply = """
    /merge also please merge these too

    - https://example.com/node-api/pull/5177
    - https://example.com/node-api/pull/5160
    """

@Test func aReplyPastedWholeShowsAsItWasSent() {
    let logged = "<pasted_content id=\"d05e\">\n\(reply)\n</pasted_content id=\"d05e\">"
    #expect(PastedContent.unwrapped(logged) == reply)
}

@Test func typedTextAroundSeveralPastesStaysAndEachPasteIsUnwrapped() {
    let logged = """
        Yo give me the proper commands ->



        <pasted_content id="6f64">
        error: one
        error: two
        </pasted_content id="6f64">


        Also check this ->

        <pasted_content id="6f64">
        warning: three
        </pasted_content id="6f64">

        """
    let shown = """
        Yo give me the proper commands ->



        error: one
        error: two


        Also check this ->

        warning: three

        """
    #expect(PastedContent.unwrapped(logged) == shown)
}

@Test func sixPastesSeparatedByRulesAllUnwrap() {
    let blocks = (1...6).map { "<pasted_content id=\"7ea6\">\ncase \($0)\n</pasted_content id=\"7ea6\">" }
    let shown = PastedContent.unwrapped("Look at these\n\n--\n\n" + blocks.joined(separator: "\n\n--\n\n"))
    #expect(shown == "Look at these\n\n--\n\n" + (1...6).map { "case \($0)" }.joined(separator: "\n\n--\n\n"))
    #expect(!shown.contains("pasted_content"))
}

@Test func aTagMentionedInASentenceStaysAsWritten() {
    let prose = [
        "It shows up wrapped as `<pasted_content id=\"d05e\"> … </pasted_content id=\"d05e\">` in the bubble.",
        "Strip <pasted_content id=\"d05e\">\nonly when it is a line of its own",
        // A whole-line opening tag with no closing one: not a paste.
        "<pasted_content id=\"d05e\">\nhello",
        // The closing tag names another paste.
        "<pasted_content id=\"d05e\">\nhello\n</pasted_content id=\"aaaa\">",
        "<pasted_content id=\"\">\nhello\n</pasted_content id=\"\">",
        "<pasted_content id=\"d0 5e\">\nhello\n</pasted_content id=\"d0 5e\">",
    ]
    for text in prose { #expect(PastedContent.unwrapped(text) == text) }
}

@Test func tagsInsideAPasteAreWhatWasPasted() {
    let quoted = "```\n<pasted_content id=\"d05e\">\nhello\n</pasted_content id=\"d05e\">\n```"
    #expect(PastedContent.unwrapped("<pasted_content id=\"6f64\">\n\(quoted)\n</pasted_content id=\"6f64\">") == quoted)
    // The same session's id inside its own paste, as when a message from it is copied back in.
    let own = "<pasted_content id=\"6f64\">\nbefore\n</pasted_content id=\"6f64\">"
    #expect(PastedContent.unwrapped("<pasted_content id=\"6f64\">\n\(own)\n</pasted_content id=\"6f64\">") == own)
}

@Test func aFenceTypedAroundAPasteKeepsTheFence() {
    #expect(PastedContent.unwrapped("```\n<pasted_content id=\"b2b9\">\nlet a = 1\n</pasted_content id=\"b2b9\">\n```") == "```\nlet a = 1\n```")
}

@Test func aCutMessageLosesTheOpeningTagOfThePasteItCutThrough() {
    #expect(PastedContent.unwrapped("Fix this:\n<pasted_content id=\"fccb\">\nline one\nline tw", truncated: true) == "Fix this:\nline one\nline tw")
    #expect(PastedContent.unwrapped("<pasted_content id=\"fccb\">\nline one\n</pasted_con", truncated: true) == "line one")
    #expect(PastedContent.unwrapped("<pasted_content id=\"fccb\">\nline one", truncated: false) == "<pasted_content id=\"fccb\">\nline one")
}

@Test func onlyAUsersRowIsUnwrapped() {
    let logged = "<pasted_content id=\"d05e\">\nhello\nthere\n</pasted_content id=\"d05e\">"
    #expect(TranscriptMessage(seq: 0, uuid: "u", role: .user, text: logged).shownText == "hello\nthere")
    // Claude quoting a transcript keeps its words.
    #expect(TranscriptMessage(seq: 1, uuid: "a", role: .assistant, text: logged).shownText == logged)
    #expect(TranscriptMessage(seq: 2, uuid: "t", role: .tools).shownText == nil)
}
