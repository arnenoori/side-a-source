import SideAProtocol
import Testing

@Test func wheelStepsAreReportsTmuxReads() {
    #expect(TermMouse.wheel(up: true, column: 10, row: 5) == Array("\u{1B}[<64;10;5M".utf8))
    #expect(TermMouse.wheel(up: false, column: 10, row: 5) == Array("\u{1B}[<65;10;5M".utf8))
    #expect(TermMouse.wheel(up: true, fine: true, column: 10, row: 5) == Array("\u{1B}[<72;10;5M".utf8))
    // tmux drops a report from outside the screen, which counts from 1.
    #expect(TermMouse.wheel(up: true, column: 0, row: -3) == Array("\u{1B}[<64;1;1M".utf8))
}

@Test func keysAreNeverTakenForTheTerminalsOwnAnswers() {
    for answer in ["\u{1B}[I", "\u{1B}[O", "\u{1B}[8;24;80t", "\u{1B}[?62;22c", "\u{1B}[0n", "\u{1B}]11;rgb:0f0f/1313/1212\u{07}"] {
        #expect(TermMouse.isAnswer(Array(answer.utf8)), "\(answer)")
    }
    for key in ["c", "\u{1B}", "\u{1B}c", "\u{1B}]", "\u{1B}[A", "\u{1B}[1;5D", "\u{1B}[Z", "\u{1B}[1;2R", "\u{1B}[3~", "\u{1B}[106;5u", "\u{1B}[200~cat\u{1B}[201~"] {
        #expect(!TermMouse.isAnswer(Array(key.utf8)), "\(key)")
    }
}

@Test func onlyWheelReportsScroll() {
    func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }
    for wheel in ["\u{1B}[<64;1;1M", "\u{1B}[<65;80;24M", "\u{1B}[<73;3;3M", "\u{1B}[<68;3;3M"] { #expect(TermMouse.isWheel(bytes(wheel)), "\(wheel)") }
    for click in ["\u{1B}[<0;1;1M", "\u{1B}[<0;1;1m", "\u{1B}[<1;1;1M", "\u{1B}[<32;4;4M"] {
        #expect(TermMouse.isReport(bytes(click)) && !TermMouse.isWheel(bytes(click)), "\(click)")
    }
    for key in ["", "a", "\u{1B}", "\u{1B}[A", "\u{1B}[<", "\u{1B}[<;1;1M", "64;1;1M"] { #expect(!TermMouse.isReport(bytes(key)), "\(key)") }
}
