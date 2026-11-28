import Foundation
import SideAProtocol
@testable import SideASessionKit
import Testing

/// The layout with the plainest records an app could have, as the Mac uses it before it has outgoing bubbles.
private struct Sent: OutgoingTurn {
    let id: String
    let at: Date
    var isPendingNote = false
    var waits = false
}

private struct Answer: Hashable, Identifiable { let id: String }

private typealias Layout = TranscriptLayout<Answer, Sent>

private func tool(_ id: String, _ name: String = "Bash", status: TranscriptTool.Status = .ok, at: Double? = nil, ended: Double? = nil) -> TranscriptTool {
    TranscriptTool(id: id, name: name, summary: name, status: status, startedAt: at, endedAt: ended)
}

private func message(_ seq: Int, _ role: TranscriptRole, _ text: String = "", at: Double? = nil, tools: [TranscriptTool] = []) -> TranscriptMessage {
    TranscriptMessage(seq: seq, uuid: "u\(seq)", role: role, at: at, text: text, tools: tools)
}

@Test func aShortRunOfStepsStaysFlatAndALongOneFoldsIntoAGroup() {
    let three = Layout.items(messages: [message(1, .user, "go"), message(2, .tools, tools: [tool("a"), tool("b"), tool("c")])], earlier: 0, working: true)
    #expect(three.map(\.id) == ["m-1", "t-a", "t-b", "t-c"])
    let four = Layout.items(messages: [message(1, .user, "go"), message(2, .tools, tools: [tool("a", at: 10, ended: 12), tool("b"), tool("c"), tool("d", at: 70, ended: 75)])],
                            earlier: 0, working: true)
    #expect(four.map(\.id) == ["m-1", "g-a"])
    guard case .group(let group) = four[1] else { return #expect(Bool(false)) }
    #expect(group.tools.count == 4 && group.title == "Worked for 1m 5s · 4 steps" && !group.running)
    // The group keeps the id of its first step, so a fourth step arriving changes what the row is, not which row.
    #expect(TranscriptRules.flatRun == 3)
}

@Test func aTurnEndsWithItsLastReplyOnceTheSessionIsNoLongerWorking() {
    let messages = [message(1, .user, "go", at: 100), message(2, .assistant, "partway", at: 110), message(3, .assistant, "done", at: 160)]
    #expect(Layout.items(messages: messages, earlier: 0, working: true).endedTurns.isEmpty)
    let settled = Layout.items(messages: messages, earlier: 2, working: false)
    #expect(settled.map(\.id) == ["earlier", "m-1", "m-2", "m-3", "end-3"] && settled.endedTurns == [3])
    guard case .turnEnd(let end) = settled[4] else { return #expect(Bool(false)) }
    #expect(end.duration == 60)
}

@Test func theAppsOwnSentMessagesFallWhereTheyWereSent() {
    let messages = [message(1, .user, "first", at: 100), message(2, .assistant, "reply", at: 200)]
    let items = Layout.items(messages: messages, earlier: 0, working: true, outgoing: [Sent(id: "late", at: Date(timeIntervalSince1970: 300)), Sent(id: "mid", at: Date(timeIntervalSince1970: 150))])
    // The one sent after the reply starts the next turn, so the turn before it has ended; one that waits ends nothing.
    #expect(items.map(\.id) == ["m-1", "o-mid", "m-2", "end-2", "o-late"])
    let queued = Layout.items(messages: messages, earlier: 0, working: true, outgoing: [Sent(id: "late", at: Date(timeIntervalSince1970: 300), waits: true)])
    #expect(queued.map(\.id) == ["m-1", "m-2", "o-late"])
    #expect(Layout.items(messages: [], earlier: 0, answered: [Answer(id: "r1")]).map(\.id) == ["a-r1"])
}

private func shown(_ messages: [TranscriptMessage], _ outgoing: [Sent], working: Bool = true, echoes: Echoes = Echoes()) -> [Layout.Item] {
    Layout.folded(Layout.items(messages: messages, earlier: 0, working: working, outgoing: outgoing), working: working, since: nil, echoes: echoes)
}

@Test func theSessionsCopyOfASentMessageKeepsTheBubblesRowAndTheTurnItOpened() {
    let before = [message(1, .user, "go", at: 100), message(2, .assistant, "done", at: 110)]
    let sending = shown(before, [Sent(id: "x", at: Date(timeIntervalSince1970: 200))])
    #expect(sending.map(\.id) == ["m-1", "m-2", "end-2", "o-x", "fold-o-x"])
    // The copy arrives with the turn's first step.
    let after = before + [message(3, .user, "go on", at: 201), message(4, .tools, at: 202, tools: [tool("a", status: .running)])]
    let echoes = Echoes(after, sent: ["u3": "x"])
    let echoed = shown(after, [], echoes: echoes)
    #expect(echoed.map { echoes.id(of: $0) } == sending.map(\.id))
    #expect(Layout.rows(echoed, echoes: echoes).map(\.id) == Layout.rows(sending).map(\.id))
    guard case .turn(let fold) = echoed.last else { return #expect(Bool(false)) }
    #expect(fold.live && fold.items.map(\.id) == ["t-a"])
    // Without the pair, as on the Mac, the row is the copy's own.
    #expect(shown(after, []).map(\.id) == ["m-1", "m-2", "end-2", "m-3", "fold-m-3"])
    // One entry read as two messages is still one sent message.
    let twice = [message(5, .user, "look", at: 300), TranscriptMessage(seq: 6, uuid: "u5", role: .user, at: 300, text: "and this")]
    let split = Echoes(twice, sent: ["u5": "y"])
    #expect(twice.map { split.id(of: Layout.Item.user($0)) } == ["o-y", "m-6"])
}

@Test func aQueuedMessageWaitsBelowTheRunningTurnAndOpensTheNextOneWhereItWaited() {
    let running = [message(1, .user, "go", at: 100), message(2, .tools, at: 150, tools: [tool("a")]),
                   message(3, .tools, at: 250, tools: [tool("b", status: .running)])]
    let queued = Sent(id: "q", at: Date(timeIntervalSince1970: 200), waits: true)
    // Queued between two steps, it stays below the later one, and the turn goes on under one fold.
    let waiting = shown(running, [queued])
    #expect(waiting.map(\.id) == ["m-1", "fold-m-1", "o-q"])
    guard case .turn(let fold) = waiting[1] else { return #expect(Bool(false)) }
    #expect(fold.live && fold.started == Date(timeIntervalSince1970: 100) && fold.items.map(\.id) == ["t-a", "t-b"])
    let answered = running + [message(4, .assistant, "done", at: 260)]
    #expect(shown(answered, [queued]).map(\.id) == ["m-1", "fold-m-1", "m-4", "o-q"])

    // Sent once the turn is over, it ends that turn and opens the next from where it waited.
    let next = shown(answered, [Sent(id: "q", at: Date(timeIntervalSince1970: 270))])
    #expect(next.map(\.id) == ["m-1", "fold-m-1", "m-4", "end-4", "o-q", "fold-o-q"])
    guard case .turn(let ended) = next[1], case .turn(let started) = next[5] else { return #expect(Bool(false)) }
    #expect(!ended.live && ended.duration == 160 && started.live && started.started == Date(timeIntervalSince1970: 270))
    // Then the session's copy of it takes its place.
    let echoed = answered + [message(5, .user, "and then", at: 271)]
    let echoes = Echoes(echoed, sent: ["u5": "q"])
    #expect(shown(echoed, [], echoes: echoes).map { echoes.id(of: $0) } == next.map(\.id))
}

@Test func rowsKeepEachMessageWithTheStepsThatFollowIt() {
    let items = Layout.items(messages: [message(1, .user, "go"), message(2, .tools, tools: [tool("a"), tool("b")]), message(3, .assistant, "done")], earlier: 0)
    let rows = Layout.rows(items)
    #expect(rows.map(\.id) == ["m-1", "m-3"] && rows[0].items.count == 3 && rows[1].items.map(\.id) == ["m-3", "end-3"])
}

@Test func aFinishedTurnsWorkFoldsBehindOneLineAndItsAnswerStaysOut() {
    let messages = [message(1, .user, "go", at: 100), message(2, .tools, at: 101, tools: [tool("a"), tool("b")]), message(3, .assistant, "done", at: 220)]
    let items = Layout.items(messages: messages, earlier: 0, working: false)
    let folded = Layout.folded(items, working: false, since: nil)
    #expect(folded.map(\.id) == ["m-1", "fold-m-1", "m-3", "end-3"])
    guard case .turn(let fold) = folded[1] else { return #expect(Bool(false)) }
    #expect(fold.items.map(\.id) == ["t-a", "t-b"] && fold.duration == 120 && !fold.live && !fold.holds(message: 3))
    // While it works, the fold is live and has no length yet.
    let live = Layout.folded(Layout.items(messages: Array(messages.prefix(2)), earlier: 0, working: true), working: true, since: Date(timeIntervalSince1970: 100))
    guard case .turn(let running) = live.last else { return #expect(Bool(false)) }
    #expect(running.live && running.duration == nil && running.started == Date(timeIntervalSince1970: 100))
}

@Test func aStepReadsAsOneShortSentence() {
    func label(_ name: String, _ action: IslandAction, status: TranscriptTool.Status = .ok) -> String {
        ToolLabel(TranscriptTool(id: "t", name: name, summary: "", action: action, status: status)).accessibilityText
    }
    #expect(label("Bash", .command("swift test")) == "Ran swift test")
    #expect(label("Bash", .command("swift test"), status: .running) == "Running swift test")
    #expect(label("Read", .read(path: "/r/app/Sources/Store.swift")) == "Read Store.swift")
    #expect(label("Glob", .search("**/*.swift")) == "Listed **/*.swift")
    #expect(ToolLabel(TranscriptTool(id: "t", name: "TodoWrite", summary: "", status: .ok)).accessibilityText == "Updated the plan")
    #expect(TranscriptTool(id: "t", name: "Bash", summary: "", status: .ok, startedAt: 10, endedAt: 12.5).duration == 2.5)
    #expect(SessionFormat.duration(0.4) == nil && SessionFormat.duration(0.4, exact: true) == "0.4s" && SessionFormat.duration(72) == "1m 12s" && SessionFormat.duration(3700) == "1h 1m")
}
