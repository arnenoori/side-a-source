import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// `claude -p` as the delegate sees it, never the real one: each run is answered from a script, and what it was given is kept.
final class FakeClaude: @unchecked Sendable {
    struct Run { let arguments: [String]; let input: String; let environment: [String: String]; let folder: URL; let folderWasEmpty: Bool }

    private let lock = NSLock()
    private var script: [ProcessRunner.Result] = []
    private var made: [Run] = []

    var runs: [Run] { lock.withLock { made } }

    /// The CLI's JSON result with `result` as Claude's words.
    static func answering(_ words: String) -> ProcessRunner.Result {
        let envelope: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "duration_ms": 1_200, "num_turns": 1, "result": words]
        return ProcessRunner.Result(status: 0, output: (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data())
    }

    static let timedOut = ProcessRunner.Result(status: 15, timedOut: true)

    func then(_ results: ProcessRunner.Result...) { lock.withLock { script += results } }

    var delegate: ClaudeCallDelegate {
        ClaudeCallDelegate(launch: .init(binary: "/nonexistent/claude", env: ["HOME": "/Users/you", "CLAUDE_CONFIG_DIR": "/Users/you/profile"]), run: { binary, arguments, environment, input, folder, _ in
            let empty = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["?"]).isEmpty
            return self.lock.withLock {
                self.made.append(Run(arguments: [binary] + arguments, input: String(decoding: input, as: UTF8.self), environment: environment, folder: folder,
                                     folderWasEmpty: empty))
                return self.script.isEmpty ? FakeClaude.answering("not JSON") : self.script.removeFirst()
            }
        })
    }
}

@MainActor @Test func theRealCallsDelegationEventsReadAsTheBrokerExpects() throws {
    func events(_ name: String) throws -> [LiveEvent] {
        try LiveFixture.lines(name).map { line in
            guard case .event(_, let event) = LiveFrames.parse(line) else { Issue.record("unread: \(line.prefix(80))"); return .other("") }
            return event
        }
    }
    let client = try events("client-delegation")
    #expect(client.first == .started && client.last == .closed(reason: "close_requested", seconds: 51))
    #expect(client.filter { if case .delegated(let delegation) = $0 { delegation.forClient && delegation.responseID == nil } else { false } }.count == 2)
    #expect(client.filter { if case .appended = $0 { true } else { false } }.count == 5)
    #expect(client.contains(.usage(seconds: 15, active: 15, paused: 0)))
    var heard = LiveCallConversation()
    for event in client.prefix(while: { if case .delegated = $0 { false } else { true } }) {
        if case .heard(let piece, let at, _) = event { heard.heard(piece, at: at) }
        if case .said(let piece, _, _) = event { heard.said(piece) }
    }
    // When the first delegation came, the question it is about had been heard in full.
    #expect(heard.latest == "Hey, what is the agent doing right now" && heard.covers(2_400))
    let responses = try events("responses-delegation")
    let calls = responses.compactMap { if case .functionCall(_, let function) = $0 { function } else { nil } }
    #expect(calls.map(\.name) == ["tell_agent"])
    #expect(calls.first.map { CallDecision.from($0) } == .success(.tell(message: "After the current `pytest -k retry` turn finishes, add a test for the retry limit.",
                                                                        when: "after_turn")))
    #expect(responses.contains(.responseDone(delegationID: "item_001", responseID: "resp_001", status: "completed")))
}

@MainActor @Test func aClientDelegationIsDecidedByClaudeFromWhatWasHeardAndAnsweredForThatDelegation() async throws {
    let claude = FakeClaude()
    claude.then(FakeClaude.answering(#"{"action":"say","text":"It fixed the retry and is running the tests."}"#))
    let scene = try await CallScene(claude: claude.delegate)
    defer { scene.close() }
    _ = try await scene.start()
    #expect(scene.live.created.first?.body["session"]?["delegation"]?["type"]?.string == "client")
    // The owner's real call, up to its first delegation.
    let lines = try LiveFixture.lines("client-delegation")
    let first = try #require(lines.firstIndex { $0.contains("session.delegation.created") })
    for line in lines[...first] { scene.live.send(line) }
    #expect(await eventually { scene.answers("item_001") == ["It fixed the retry and is running the tests."] })
    // Held before anything was decided, so the voice's own "I'll pass that along" was never asked for.
    let sent = scene.live.commands.compactMap { command -> String? in
        guard let id = command["delegation_id"]?.string else { return nil }
        return (command["type"]?.string == "session.thinking.append" ? "hold " : "answer ") + id
    }
    #expect(sent == ["hold item_001", "answer item_001"])
    #expect(scene.holds == ["item_001"])
    let run = try #require(claude.runs.first)
    #expect(run.input.contains(#"user: "Hey, what is the agent doing right now""#) && run.input.contains(#"title: "Fix the build""#))
    #expect(run.input.contains(#"the agent wrote: "Tests are failing in App.swift""#) && run.input.contains("Last instruction: none."))
    // Headless, with nothing to act with: no tools, no MCP servers, no slash commands, none of the user's setup, nothing saved.
    let arguments = run.arguments
    for flag in ["-p", "--strict-mcp-config", "--disable-slash-commands", "--safe-mode", "--no-session-persistence"] { #expect(arguments.contains(flag), "\(flag)") }
    #expect(arguments.firstIndex(of: "--tools").map { arguments[$0 + 1] } == "" && arguments.firstIndex(of: "--model").map { arguments[$0 + 1] } == "haiku")
    #expect(arguments.firstIndex(of: "--system-prompt").map { arguments[$0 + 1] } == LiveCallDelegation.system)
    #expect(run.folderWasEmpty && run.folder.path.hasPrefix(FileManager.default.temporaryDirectory.path) && !FileManager.default.fileExists(atPath: run.folder.path))
    #expect(run.environment == ["HOME": "/Users/you", "CLAUDE_CONFIG_DIR": "/Users/you/profile"])
    // Replayed after a reconnect, the same delegation is never decided twice.
    scene.live.send(lines[first])
    scene.live.send(LiveEvents.delegated("item_009", at: 1))
    #expect(await eventually { claude.runs.count == 2 })
    #expect(scene.answers("item_001").count == 1)
    #expect(await eventually { scene.log.recent.contains { $0.contains("delegation answered by claude: say") } })
}

@MainActor @Test func aDelegatedInstructionGoesAtOnceAndOneNeedingFaceIDWaitsForTheUser() async throws {
    let claude = FakeClaude()
    claude.then(FakeClaude.answering(#"{"action":"tell_agent","message":"Also add a test for the retry limit.","when":"after_turn"}"#))
    let scene = try await CallScene(claude: claude.delegate)
    defer { scene.close() }
    let started = try await scene.start()
    scene.live.send(LiveEvents.heard("Tell it to also add a test for the retry limit", event: "ev_h1", at: 1_000))
    scene.live.send(LiveEvents.delegated("item_1", at: 1_000))
    #expect(await eventually { scene.desk.proposal?.state == .proposed })
    let proposal = try #require(scene.desk.proposal)
    #expect(proposal.text == "Also add a test for the retry limit." && proposal.delivery == .afterTurn)
    #expect(await eventually { scene.answers("item_1").first?.contains("Sending this to the agent now") == true })
    // The phone sent it; the voice hears so, as itself, not as the delegation's answer.
    scene.desk.reply(proposal.text, key: "k-1")
    _ = try scene.ack(started, proposal.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-1"))).get()
    #expect(await eventually { scene.spoken("was sent to the agent") })
    #expect(scene.live.commands("session.commentary.append").contains { $0["delegation_id"] == .null && $0["content"]?.string?.contains("was sent") == true })

    // A permissive session: the reply route needs Face ID, so the phone shows it and waits for the user.
    scene.desk.mode = .some(.bypassPermissions)
    claude.then(FakeClaude.answering(#"{"action":"tell_agent","message":"Deploy to staging","when":"now"}"#))
    scene.live.send(LiveEvents.delegated("item_2", at: 2_000))
    #expect(await eventually { scene.desk.proposal?.state == .proposed && scene.desk.proposal?.text == "Deploy to staging" })
    #expect(await eventually { scene.answers("item_2").first?.contains("it's on their screen and to confirm it there") == true })
    let waiting = try #require(scene.desk.proposal)
    #expect(try scene.ack(started, waiting.id, CallProposalAck(outcome: .discarded)).get().proposal?.state == .discarded)
    // A shell command needs it in any mode.
    scene.desk.mode = .some(.default)
    claude.then(FakeClaude.answering(#"{"action":"tell_agent","message":"!rm -rf build","when":"now"}"#))
    scene.live.send(LiveEvents.delegated("item_3", at: 3_000))
    #expect(await eventually { scene.desk.proposal?.text == "!rm -rf build" && scene.answers("item_3").first?.contains("confirm it there") == true })
    let shell = try #require(scene.desk.proposal)
    #expect(try scene.ack(started, shell.id, CallProposalAck(outcome: .discarded)).get().proposal?.state == .discarded)
    #expect(scene.desk.replies.count == 1)

    // Sent hands-free, and the Mac wanted Face ID after all: the phone kept it, and the voice says where it is.
    claude.then(FakeClaude.answering(#"{"action":"tell_agent","message":"Push the branch","when":"now"}"#))
    scene.live.send(LiveEvents.delegated("item_4", at: 4_000))
    #expect(await eventually { scene.desk.proposal?.text == "Push the branch" })
    let pushed = try #require(scene.desk.proposal)
    // The phone hears of the proposal before the voice's answer has crossed the socket.
    #expect(await eventually { scene.answers("item_4").first?.contains("Sending this to the agent now") == true })
    #expect(try scene.ack(started, pushed.id, CallProposalAck(outcome: .failed, reason: "confirm_required")).get().proposal?.state == .proposed)
    #expect(await eventually { scene.spoken("needs the user to confirm it on their phone") })
    // Confirmed with Face ID, it went; then Take Back on the phone took it out before the agent read it.
    scene.desk.reply("Push the branch", key: "k-4")
    #expect(try scene.ack(started, pushed.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-4", delivery: .queued))).get().proposal?.state == .queued)
    #expect(try scene.ack(started, pushed.id, CallProposalAck(outcome: .withdrawn)).get().proposal?.state == .withdrawn)
    #expect(await eventually { scene.spoken("took the instruction back on their phone") })
}

@MainActor @Test func aRetryAfterThePhonesOwnFailureIsWhatTheVoiceHears() async throws {
    let scene = try await CallScene()
    defer { scene.close() }
    let started = try await scene.start()
    scene.live.send(LiveEvents.tell("call_r", "Run the linter"))
    #expect(await eventually { scene.desk.proposal?.state == .proposed })
    let proposal = try #require(scene.desk.proposal)
    #expect(try scene.ack(started, proposal.id, CallProposalAck(outcome: .failed, reason: "unreachable")).get().proposal?.state == .failed)
    #expect(await eventually { scene.spoken("The instruction was not sent: unreachable") })
    scene.desk.reply("Run the linter", key: "k-r")
    #expect(try scene.ack(started, proposal.id, CallProposalAck(outcome: .sent, item: CallSentItem(key: "k-r"))).get().proposal?.state == .sent)
    #expect(await eventually { scene.spoken("was sent to the agent") })
}

@MainActor @Test func whatClaudeCantDecideOpenAIsModelDecidesAtOnceAndTwiceHandsItTheCall() async throws {
    let claude = FakeClaude()
    claude.then(FakeClaude.answering("Sure, I'll tell the agent."), FakeClaude.answering(#"{"action":"say","text":"It's on the tests."}"#), FakeClaude.timedOut,
                FakeClaude.answering("not JSON"))
    let scene = try await CallScene(claude: claude.delegate)
    defer { scene.close() }
    let started = try await scene.start()
    scene.live.send(LiveEvents.heard("Add a test for the retry limit", event: "ev_h1", at: 1_000))
    // No decision from Claude: the same request goes to OpenAI's delegated model, run by the Mac, and the caller never
    // has to say it again.
    scene.live.send(LiveEvents.delegated("item_1", at: 1_000))
    #expect(await eventually { scene.desk.proposal?.text == "Add a test for the retry limit" })
    #expect(await eventually { scene.answers("item_1").first?.contains("Sending this to the agent now") == true })
    let body = try #require(scene.live.responses.first)
    #expect(body["model"]?.string == LiveCall.delegateModel && body["store"] == .bool(false) && body["parallel_tool_calls"] == .bool(false))
    #expect(body["tools"]?.array?.compactMap { $0["name"]?.string } == LiveCall.Tool.allCases.map(\.rawValue))
    #expect(body["input"]?.array?.first?["content"]?.string?.contains(#"user: "Add a test for the retry limit""#) == true)
    _ = try scene.ack(started, try #require(scene.desk.proposal).id, CallProposalAck(outcome: .discarded))
    // A decision in between: the next failure is the first in a row again.
    scene.live.send(LiveEvents.delegated("item_2", at: 1_000))
    #expect(await eventually { scene.answers("item_2") == ["It's on the tests."] })
    scene.live.send(LiveEvents.delegated("item_3", at: 1_000))
    #expect(await eventually { scene.answers("item_3").first?.contains("Sending this to the agent now") == true })
    #expect(scene.live.responses.count == 2 && !scene.log.recent.contains { $0.contains("passes from claude") })
    _ = try scene.ack(started, try #require(scene.desk.proposal).id, CallProposalAck(outcome: .discarded))
    // Two in a row: OpenAI's model decides from now on, and Claude isn't run again on this call.
    scene.live.send(LiveEvents.delegated("item_4", at: 1_000))
    #expect(await eventually { scene.answers("item_4").count == 1 && scene.live.responses.count == 3 })
    #expect(scene.log.recent.contains { $0.contains("passes from claude to openai") })
    scene.live.send(LiveEvents.delegated("item_5", at: 1_000))
    #expect(await eventually { scene.answers("item_5").count == 1 && scene.live.responses.count == 4 })
    #expect(claude.runs.count == 4)
    // Claude sits out the next call too.
    #expect((try? scene.broker.hangUp("s1", started.callID, device: "d1").get()) != nil)
    _ = try await scene.start()
    #expect(scene.live.created.last?.body["session"]?["delegation"]?["type"]?.string == "responses")
    #expect(claude.runs.count == 4)
}

@MainActor @Test func neitherDelegateDecidingAsksTheCallerToSayItAgain() async throws {
    let claude = FakeClaude()
    claude.then(FakeClaude.answering("Sure."))
    let scene = try await CallScene(claude: claude.delegate)
    defer { scene.close() }
    scene.live.respond(#"{"status":"incomplete","output":[]}"#)
    _ = try await scene.start()
    scene.live.send(LiveEvents.delegated("item_1", at: 1))
    #expect(await eventually { scene.answers("item_1") == [CallBroker.again] })
    #expect(scene.desk.proposal == nil && scene.live.responses.count == 1)
}

/// A stand-in `claude` on disk that writes down where and how it ran.
private func fakeClaude(sleeping: Bool = false) throws -> (binary: URL, record: URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fake-claude-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let binary = folder.appendingPathComponent("claude"), record = folder.appendingPathComponent("record")
    try """
    #!/bin/sh
    pwd > "$FAKE_RECORD.pwd"
    ls -A | wc -l | tr -d ' ' > "$FAKE_RECORD.count"
    env > "$FAKE_RECORD.env"
    for argument in "$@"; do printf '%s\\n--\\n' "$argument"; done > "$FAKE_RECORD.args"
    cat > "$FAKE_RECORD.input"
    \(sleeping ? "exec sleep 30" : "")
    printf '%s' '{"type":"result","subtype":"success","is_error":false,"result":"{\\"action\\":\\"withdraw\\"}"}'
    """.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    return (binary, record)
}

@Test func claudeRunsInAnEmptyFolderOfItsOwnOnTheLaunchsEnvironmentAlone() async throws {
    let fake = try fakeClaude()
    defer { try? FileManager.default.removeItem(at: fake.binary.deletingLastPathComponent()) }
    let delegate = ClaudeCallDelegate(launch: .init(binary: fake.binary.path, env: ["PATH": "/usr/bin:/bin", "FAKE_RECORD": fake.record.path]))
    var call = LiveCallConversation()
    call.heard("take that back", at: 0)
    let ask = CallDelegateAsk(context: LiveCall.Context(title: "Fix the retry", folder: "~/api", agent: .claude, status: .working), conversation: call)
    #expect(try await delegate.decide(ask) == .withdraw)
    func read(_ suffix: String) throws -> String { try String(contentsOfFile: fake.record.path + suffix, encoding: .utf8) }
    let folder = try read(".pwd").trimmingCharacters(in: .whitespacesAndNewlines), count = try read(".count").trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(folder.contains("SideA-call-") && count == "0")
    #expect(!FileManager.default.fileExists(atPath: folder))
    // Nothing of this process's own environment: only what the bridge's launch gave.
    let environment = try read(".env")
    #expect(environment.contains("FAKE_RECORD=") && !environment.contains("HOME=") && !environment.contains("XPC_SERVICE_NAME="))
    #expect(try read(".args").components(separatedBy: "\n--\n").dropLast() == ClaudeCallDelegate.arguments(model: "haiku")[...])
    #expect(try read(".input") == LiveCallDelegation.input(ask))
}

@Test func aClaudeRunPastItsTimeIsGivenUpOn() async throws {
    let fake = try fakeClaude(sleeping: true)
    defer { try? FileManager.default.removeItem(at: fake.binary.deletingLastPathComponent()) }
    var delegate = ClaudeCallDelegate(launch: .init(binary: fake.binary.path, env: ["PATH": "/usr/bin:/bin", "FAKE_RECORD": fake.record.path]))
    delegate.timeout = 0.3
    let ask = CallDelegateAsk(context: LiveCall.Context(title: "T", folder: nil, agent: .claude, status: .idle), conversation: LiveCallConversation())
    await #expect(throws: CallDelegateFailure.timedOut) { try await delegate.decide(ask) }
    let missing = ClaudeCallDelegate(launch: .init(binary: fake.binary.path + "-gone", env: [:]))
    await #expect(throws: CallDelegateFailure.failed("couldn't start claude")) { try await missing.decide(ask) }
}

@Test func openAIsAnswerIsItsFunctionCallElseItsWords() {
    func decision(_ text: String) -> CallDecision? { ResponsesCallDelegate.decision(Data(text.utf8)) }
    #expect(decision(FakeLive.tellResponse("Run it", when: "now")) == .tell(message: "Run it", when: "now"))
    #expect(decision(#"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Which test do you mean?"}]}]}"#)
            == .say("Which test do you mean?"))
    #expect(decision(#"{"status":"incomplete","output":[{"type":"message","content":[{"type":"output_text","text":"Which"}]}]}"#) == nil)
    #expect(decision(#"{"status":"completed","output":[{"type":"function_call","name":"approve","arguments":"{}"}]}"#) == nil)
    #expect(decision(#"{"status":"completed","output":[]}"#) == nil)
}
