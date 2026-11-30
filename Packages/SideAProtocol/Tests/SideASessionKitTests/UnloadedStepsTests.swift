import Foundation
import SideAProtocol
@testable import SideASessionKit
import Testing

private struct Sent: OutgoingTurn {
    let id: String
    let at: Date
    var isPendingNote = false
    var waits = false
}

private struct Answer: Hashable, Identifiable { let id: String }

private typealias Layout = TranscriptLayout<Answer, Sent>

private func message(_ seq: Int, _ role: TranscriptRole, _ text: String = "", at: Double) -> TranscriptMessage {
    let tools = role == .tools ? [TranscriptTool(id: "t\(seq)", name: "Bash", summary: "make", status: .ok, startedAt: at, endedAt: at + 1)] : []
    return TranscriptMessage(seq: seq, uuid: "u\(seq)", role: role, at: at, text: role == .tools ? nil : text, tools: tools)
}

/// An opening page with context: two turns' prompts and replies, the steps between them left out, then the newest steps.
private let opened = [message(120, .user, "Fix the flaky build", at: 100), message(161, .assistant, "Fixed.", at: 400),
                      message(162, .user, "Now the whole suite", at: 460), message(163, .assistant, "Running every shard.", at: 466),
                      message(300, .tools, at: 1200), message(301, .tools, at: 1210)]

@Test func leftOutRowsShowWhereTheyWereAsStepsInTheirTurn() {
    let items = Layout.items(messages: opened, earlier: 120, working: true)
    #expect(items.map(\.id) == ["earlier", "m-120", "unloaded-121-161", "m-161", "end-161", "m-162", "m-163", "unloaded-164-300", "t-t300", "t-t301"])
    let folded = Layout.folded(items, working: true, since: nil)
    #expect(folded.map(\.id) == ["earlier", "m-120", "fold-m-120", "m-161", "end-161", "m-162", "fold-m-162"])
    guard case .turn(let done) = folded[2], case .turn(let live) = folded[6] else { return #expect(Bool(false)) }
    #expect(done.items.map(\.id) == ["unloaded-121-161"] && done.duration == 300, "a turn whose steps all were left out still folds them")
    #expect(live.live && live.items.map(\.id) == ["m-163", "unloaded-164-300", "t-t300", "t-t301"])
}

@Test func contiguousRowsLeaveNothingOut() {
    let rows = (0..<6).map { message($0, $0 == 0 ? .user : .tools, "go", at: Double($0)) }
    #expect(!Layout.items(messages: rows, earlier: 0, working: true).contains { if case .unloaded = $0 { true } else { false } })
}
