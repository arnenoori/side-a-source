import SideAProtocol
import XCTest
@testable import SideARemote

/// A running turn ends the transcript on the conversation and one line: what it does now, its clock and size, its plan.
@MainActor
final class LiveLineTests: XCTestCase {
    private func tool(_ id: String, _ command: String, at: Timestamp, status: TranscriptTool.Status = .ok) -> TranscriptTool {
        TranscriptTool(id: id, name: "Bash", summary: command, action: .command(command), status: status,
                       startedAt: at, endedAt: status == .running ? nil : at + 1)
    }

    private func request(_ id: String, question: Bool = false) -> RemoteRequest {
        RemoteRequest(id: id, sessionID: "s", agent: .claude, tool: question ? "AskUserQuestion" : "Bash",
                      action: question ? .question([IslandQuestion(question: "Where?", header: nil, options: [], multiSelect: false)]) : .command("ls"),
                      headline: "Allow Bash", risk: .normal, answers: [.allow, .deny], title: "t", arrivedAt: 1)
    }

    private func session(_ status: SessionStatus = .working, queued: [String] = [], mail: MailState? = nil) -> RemoteSession {
        var session = RemoteSession(id: "s", agent: .claude, title: "t", project: "p", status: status, mail: mail)
        session.queued = queued.isEmpty ? nil : queued.enumerated().map { QueuedReply(id: "q\($0.offset)", text: $0.element) }
        return session
    }

    private func layout(_ messages: [TranscriptMessage], working: Bool = true, mail: MailState? = nil) -> [TranscriptItem] {
        let items = TranscriptLayout.items(messages: messages, earlier: 0, working: working, mail: mail)
        return LiveTurn.gathered(TranscriptLayout.folded(items, working: working, since: nil))
    }

    private func liveFold(_ items: [TranscriptItem]) throws -> TurnFold {
        try XCTUnwrap(items.lazy.compactMap { if case .turn(let fold) = $0, fold.live { fold } else { nil } }.first)
    }

    private var working: [TranscriptMessage] {
        [
            TranscriptMessage(seq: 0, uuid: "u", role: .user, at: 0, text: "Add LAN mode."),
            TranscriptMessage(seq: 1, uuid: "a", role: .assistant, at: 1, text: "I'll start with the listener on the Mac."),
            TranscriptMessage(seq: 2, uuid: "t", role: .tools, at: 2, tools: [tool("t1", "ls", at: 2), tool("t2", "swift build", at: 3, status: .running)]),
        ]
    }

    func testWorkingWithoutAPlanEndsOnThePromptTheWordsAndTheRunningStep() throws {
        let items = layout(working)
        XCTAssertTrue(items.contains { if case .user = $0 { true } else { false } }, "the prompt stays in view")
        guard case .turn(let fold) = items.last else { return XCTFail("the running turn is last: \(items.map(\.id))") }
        XCTAssertEqual(fold.latestWords?.text, "I'll start with the listener on the Mac.", "the agent's latest words show above the line")
        let line = LiveLine(fold: fold, hold: nil, plan: nil, step: nil, agent: .claude)
        XCTAssertEqual(line.verb, "Running")
        XCTAssertEqual(line.target, "swift build")
        XCTAssertEqual(line.tone, .working)
        XCTAssertEqual(line.steps, 2)
        XCTAssertNil(line.plan)
        XCTAssertNil(line.headline, "the step itself leads the line")
        XCTAssertEqual(LiveLine.meta(elapsed: 147.6, steps: line.steps), "2 steps · 2m 27s")
        XCTAssertEqual(LiveLine.clockRoom(599), "00m 00s", "the clock keeps the room of its widest minute, so the step beside it holds still")
        XCTAssertEqual(LiveLine.clockRoom(4000), "00h 00m")
    }

    func testAPlanShowsAsItsProgressInTheSameLine() throws {
        let fold = try liveFold(layout(working))
        let plan = TurnPlan(steps: [TranscriptTodo(text: "Advertise", status: .completed), TranscriptTodo(text: "Listen", status: .inProgress),
                                    TranscriptTodo(text: "Pin", status: .pending), TranscriptTodo(text: "Test", status: .pending)])
        let line = LiveLine(fold: fold, hold: nil, plan: plan, step: nil, agent: .codex)
        XCTAssertEqual(line.plan, LiveLine.Plan(step: 2, total: 4, title: "Listen"), "the step in progress, by its place, not the count done")
        XCTAssertEqual(line.headline, "Listen", "the plan step leads the line without a tap")
        XCTAssertEqual(line.verb, "Running", "the step it is on follows under it")
        XCTAssertEqual(line.icon, .symbol("checklist"))
        XCTAssertNil(LiveLine(fold: fold, hold: nil, plan: TurnPlan(steps: []), step: nil, agent: .codex).plan, "an empty plan shows nothing")
        let done = TurnPlan(steps: [TranscriptTodo(text: "Advertise", status: .completed), TranscriptTodo(text: "Listen", status: .completed)])
        let finished = LiveLine(fold: fold, hold: nil, plan: done, step: nil, agent: .codex)
        XCTAssertEqual(finished.plan, LiveLine.Plan(step: 2, total: 2, title: nil))
        XCTAssertNil(finished.headline, "a plan with every step done leaves the line to the step")
    }

    func testAFailedStepReadsAsFailedNotOnlyByAnIcon() throws {
        var messages = working
        messages[2] = TranscriptMessage(seq: 2, uuid: "t", role: .tools, at: 2, tools: [tool("t1", "swift test", at: 2, status: .failed)])
        let fold = try liveFold(layout(messages))
        let line = LiveLine(fold: fold, hold: nil, plan: nil, step: nil, agent: .claude)
        XCTAssertEqual(line.tone, .failed)
        XCTAssertEqual(line.verb, "Failed", "said in words as well as in red")
        XCTAssertEqual(line.target, "swift test")
        XCTAssertEqual(line.icon, .symbol("xmark.circle.fill"))
        let plan = TurnPlan(steps: [TranscriptTodo(text: "Test", status: .inProgress)])
        XCTAssertEqual(LiveLine(fold: fold, hold: nil, plan: plan, step: nil, agent: .claude).icon, .symbol("xmark.circle.fill"),
                       "under a plan step, the failure keeps its mark")
    }

    func testWaitingOnApprovalSaysWhatItWaitsFor() throws {
        let fold = try liveFold(layout(working))
        XCTAssertEqual(LiveLine.Hold.of(session(), requests: [request("q", question: true), request("r")]), .approval)
        XCTAssertEqual(LiveLine.Hold.of(session(), requests: [request("q", question: true)]), .question)
        XCTAssertEqual(LiveLine.Hold.of(session(.waiting), requests: []), .you, "held in its terminal, with nothing asked here")
        XCTAssertNil(LiveLine.Hold.of(session(), requests: []))
        XCTAssertNil(LiveLine.Hold.of(session(.waiting), requests: [request("r")], docked: true),
                     "the slot over the composer shows the ask, so the line doesn't say it again")
        let line = LiveLine(fold: fold, hold: .approval, plan: nil, step: nil, agent: .claude)
        XCTAssertEqual(line.tone, .waiting)
        XCTAssertEqual(line.headline, "Waiting for approval")
        XCTAssertEqual(line.verb, "Running", "the step it waits at stays under it")
        XCTAssertEqual(line.steps, 2, "the turn keeps its size while it waits")
        let docked = LiveLine(fold: fold, hold: nil, asked: true, plan: nil, step: nil, agent: .claude)
        XCTAssertEqual(docked.tone, .held, "held, it stops moving")
        XCTAssertNil(docked.headline)
        XCTAssertTrue(DockItem.approval(request("r")).asks)
        XCTAssertFalse(DockItem.attention(HostedAttention(name: "sa-x", kind: .trust, text: "Trust?")).asks)
    }

    func testAMessageHeldForTheNextStepSaysSoInTheConversationAfterTheLine() throws {
        let items = layout(working, mail: MailState(kind: .note, at: 5))
        guard case .mail(let mail) = items.last else { return XCTFail("its delivery shows in the conversation: \(items.map(\.id))") }
        XCTAssertEqual(mail.kind, .note)
        guard case .turn(let fold) = items[items.count - 2] else { return XCTFail("right after the running turn's line") }
        XCTAssertTrue(fold.live)
        XCTAssertEqual(fold.latestWords?.text, "I'll start with the listener on the Mac.", "the words stay with their turn")
        let stop = layout(working, mail: MailState(kind: .stop, at: 5))
        XCTAssertTrue(stop.contains { if case .mail = $0 { true } else { false } }, "a pending stop still says so in the transcript")
    }

    func testATurnThatJustFinishedIsNoticedOnceAndFoldsAway() throws {
        let running = layout(working)
        let id = try XCTUnwrap(LiveTurn.liveID(running))
        XCTAssertFalse(LiveTurn.finished(was: id, in: running), "still running")

        var done = working
        done[2] = TranscriptMessage(seq: 2, uuid: "t", role: .tools, at: 2, tools: [tool("t1", "ls", at: 2), tool("t2", "swift build", at: 3)])
        done.append(TranscriptMessage(seq: 3, uuid: "a2", role: .assistant, at: 70, text: "The listener is up."))
        let finished = layout(done, working: false)
        XCTAssertNil(LiveTurn.liveID(finished))
        XCTAssertTrue(LiveTurn.finished(was: id, in: finished))
        guard case .turn(let fold) = finished.first(where: { if case .turn = $0 { true } else { false } }) else { return XCTFail("the turn folds") }
        XCTAssertEqual(fold.summary(), "Worked for 1m 10s · 2 steps")
        XCTAssertTrue(finished.contains { if case .assistant(let message) = $0 { message.text == "The listener is up." } else { false } },
                      "the answer stands outside the finished turn")

        XCTAssertFalse(LiveTurn.finished(was: id, in: []), "a page that emptied isn't a turn that finished")
        XCTAssertFalse(LiveTurn.finished(was: nil, in: finished))
    }

    /// The live line's clock runs on this phone until it hears the turn has ended, which is after the agent's last words: a
    /// turn that wrote its answer 2 s before it stopped showed 1m 12s on its line, then "Worked for 1m 10s".
    func testATurnThatRanHereNeverSaysItWorkedLessThanItsLineLastShowed() throws {
        var done = working
        done.append(TranscriptMessage(seq: 3, uuid: "a2", role: .assistant, at: 70, text: "The listener is up."))
        guard case .turn(let fold) = layout(done, working: false).first(where: { if case .turn = $0 { true } else { false } }) else {
            return XCTFail("the turn folds")
        }
        let started = try XCTUnwrap(fold.started)
        XCTAssertEqual(fold.worked(), 70, "to its last message, for a turn that didn't run here")

        // Its line counted to the moment this phone saw it end, and the turn says at least that.
        for seen in stride(from: 70.0, through: 75.0, by: 0.25) {
            let ranUntil = started.addingTimeInterval(seen)
            let lastShown = LiveLine.clock(seen)
            let summary = fold.summary(ranUntil: ranUntil)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(fold.worked(ranUntil: ranUntil)), seen)
            XCTAssertGreaterThanOrEqual(seconds(summary), seconds(lastShown), "\(summary) after the line showed \(lastShown)")
        }
        XCTAssertEqual(fold.summary(ranUntil: started.addingTimeInterval(72)), "Worked for 1m 12s · 2 steps")
        XCTAssertEqual(fold.summary(ranUntil: started.addingTimeInterval(60)), "Worked for 1m 10s · 2 steps",
                       "seen ending before its last message (clocks apart): its last message still counts")
    }

    /// "1m 12s" as 72: what a clock or a summary says, to compare.
    private func seconds(_ text: String) -> Int {
        let words = text.replacingOccurrences(of: "Worked for ", with: "").split(separator: " ").prefix(2)
        return words.reduce(0) { total, word in
            if word.hasSuffix("h"), let n = Int(word.dropLast()) { return total + n * 3600 }
            if word.hasSuffix("m"), let n = Int(word.dropLast()) { return total + n * 60 }
            if word.hasSuffix("s"), let n = Int(word.dropLast()) { return total + n }
            return total
        }
    }

    func testTheAnswerSoFarStaysWithTheRunningTurnUnderItsSteps() throws {
        var messages = working
        messages.append(TranscriptMessage(seq: 3, uuid: "a2", role: .assistant, at: 9, text: "Built. Now the certificate."))
        let items = layout(messages)
        guard case .turn(let fold) = items.last else { return XCTFail("the line still ends the page: \(items.map(\.id))") }
        XCTAssertEqual(fold.latestWords?.text, "Built. Now the certificate.")
        XCTAssertEqual(LiveLine(fold: fold, hold: nil, plan: nil, step: nil, agent: .claude).verb, "Working", "it is writing, not on a step")
    }

    func testOpenTheLineSaysOnlyThatItWorks() throws {
        let line = LiveLine(fold: try liveFold(layout(working)), hold: nil, plan: nil, step: nil, agent: .claude, expanded: true)
        XCTAssertEqual(line.verb, "Working")
        XCTAssertNil(line.target)
    }

    func testAGroupAsTheNewestStepShowsItsLastToolNotItsOwnTitle() throws {
        let tools = (0..<5).map { tool("g\($0)", "pnpm test --shard \($0 + 1)/5", at: Double(2 + $0), status: $0 == 4 ? .running : .ok) }
        let messages = [TranscriptMessage(seq: 0, uuid: "u", role: .user, at: 0, text: "Run it."),
                        TranscriptMessage(seq: 1, uuid: "t", role: .tools, at: 2, tools: tools)]
        let line = LiveLine(fold: try liveFold(layout(messages)), hold: nil, plan: nil, step: nil, agent: .claude)
        XCTAssertEqual(line.target, "pnpm test --shard 5/5")
        XCTAssertEqual(line.steps, 5)
    }

    func testAnOpenTurnShowsItsOneRunOfStepsAsRowsNotUnderASecondHeader() throws {
        let tools = (0..<5).map { tool("g\($0)", "pnpm test --shard \($0 + 1)/5", at: Double(2 + $0), status: $0 == 4 ? .running : .ok) }
        let messages = [TranscriptMessage(seq: 0, uuid: "u", role: .user, at: 0, text: "Run it."),
                        TranscriptMessage(seq: 1, uuid: "t", role: .tools, at: 2, tools: tools)]
        let running = FoldRow.of(try liveFold(layout(messages)).items, live: true)
        XCTAssertEqual(running.map(\.id), ["more"] + tools.suffix(3).map { TranscriptItem.tool($0).id },
                       "the newest few, ending with the one the line is on")
        XCTAssertEqual(running.first, .more(2))
        XCTAssertFalse(running.contains(where: isRun), "no header besides the line")

        // Words after the run, then a step: still the one run, so no second header with a count and time of its own, and still
        // its newest few though none of it runs now.
        let done = (0..<5).map { tool("g\($0)", "pnpm test --shard \($0 + 1)/5", at: Double(2 + $0)) }
        let after = tool("e", "LANListener.swift", at: 12, status: .running)
        let around = FoldRow.of(try liveFold(layout([
            messages[0], TranscriptMessage(seq: 1, uuid: "t", role: .tools, at: 2, tools: done),
            TranscriptMessage(seq: 2, uuid: "w", role: .assistant, at: 10, text: "One test failed."),
            TranscriptMessage(seq: 3, uuid: "t2", role: .tools, at: 12, tools: [after]),
        ])).items, live: true)
        XCTAssertEqual(around.map(\.id), ["more"] + done.suffix(3).map { TranscriptItem.tool($0).id } + ["m-2", TranscriptItem.tool(after).id])
        XCTAssertFalse(around.contains(where: isRun))
        XCTAssertEqual(around.last?.id, TranscriptItem.tool(after).id)

        let finished = layout([messages[0], TranscriptMessage(seq: 1, uuid: "t", role: .tools, at: 2, tools: done),
                               TranscriptMessage(seq: 2, uuid: "a", role: .assistant, at: 9, text: "Green.")], working: false)
        let fold = try XCTUnwrap(finished.lazy.compactMap { if case .turn(let fold) = $0 { fold } else { nil } }.first)
        XCTAssertEqual(FoldRow.of(fold.items, live: false).map(\.id), done.map { TranscriptItem.tool($0).id }, "a finished turn shows every step")
    }

    private func isRun(_ row: FoldRow) -> Bool { if case .item(.group) = row { true } else { false } }

    func testLeftOutStepsCountAndTheSessionsStepLineStandsInForThem() throws {
        let messages = [TranscriptMessage(seq: 0, uuid: "u", role: .user, at: 0, text: "Migrate."),
                        TranscriptMessage(seq: 1, uuid: "a", role: .assistant, at: 1, text: "Migrating."),
                        TranscriptMessage(seq: 9, uuid: "t", role: .tools, at: 9, tools: [tool("t9", "pnpm db:migrate", at: 9, status: .running)])]
        let fold = try liveFold(layout(messages))
        XCTAssertEqual(fold.stepCount, 8, "seven left out, one shown")
        XCTAssertEqual(LiveLine(fold: fold, hold: nil, plan: nil, step: nil, agent: .claude).target, "pnpm db:migrate")

        let started = try liveFold(layout([TranscriptMessage(seq: 0, uuid: "u", role: .user, at: 0, text: "Migrate.")]))
        let said = LiveLine(fold: started, hold: nil, plan: nil, step: "Running pnpm db:migrate", agent: .claude)
        XCTAssertEqual([said.verb, said.target], ["Running", "pnpm db:migrate"], "read as the step rows read it")
        XCTAssertTrue(said.mono)
        XCTAssertEqual(said.icon, .symbol(ToolGlyph.symbol(for: "Bash")))
        let plain = LiveLine(fold: started, hold: nil, plan: nil, step: "Thinking it over", agent: .claude)
        XCTAssertEqual(plain.verb, "Thinking it over", "words it can't read as a step stay whole")
        XCTAssertNil(plain.target)
        XCTAssertEqual(LiveLine(fold: started, hold: nil, plan: nil, step: nil, agent: .claude).verb, "Working")
        XCTAssertEqual(LiveLine.meta(elapsed: nil, steps: 1), "1 step")
        XCTAssertEqual(LiveLine.meta(elapsed: 0.2, steps: 0), "1s")
    }

    func testTheDockShowsOneThingMostUrgentFirst() {
        let attention = HostedAttention(name: "sa-x", kind: .trust, text: "Trust this folder?")
        let approval = request("r"), question = request("q", question: true)
        XCTAssertEqual(DockItem.pick([question, approval], attention: attention), .approval(approval))
        XCTAssertEqual(DockItem.pick([question], attention: attention), .question(question))
        XCTAssertEqual(DockItem.pick([], attention: attention), .attention(attention))
        XCTAssertNil(DockItem.pick([], attention: nil))
    }
}
