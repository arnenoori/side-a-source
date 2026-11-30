import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// A delegate that decides only once the test lets it.
final class HeldDelegate: CallDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var open = false
    private var asked = 0
    let decision: CallDecision

    init(_ decision: CallDecision) { self.decision = decision }

    var name: String { "claude" }
    var asks: Int { lock.withLock { asked } }

    func decide(_ ask: CallDelegateAsk) async throws(CallDelegateFailure) -> CallDecision {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let now = lock.withLock { () -> Bool in
                asked += 1
                if !open { waiters.append(done) }
                return open
            }
            if now { done.resume() }
        }
        return decision
    }

    /// Lets every decision through, now and from now on.
    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            open = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in waiting { waiter.resume() }
    }

    func hold() { lock.withLock { open = false } }
}

@MainActor @Test func theVoiceSaysNothingBeforeADecisionAndOneMomentOnlyWhenItRunsLong() async throws {
    let held = HeldDelegate(.say("It's running the tests."))
    let scene = try await CallScene(claude: held)
    defer { scene.close() }
    scene.broker.timing.filler = 0.15
    _ = try await scene.start()
    scene.live.send(LiveEvents.heard("What is it doing", event: "ev_h1", at: 1_000))
    scene.live.send(LiveEvents.delegated("item_1", at: 1_000))
    // Held as it came, before anything is decided; past the filler's time the voice says "one moment", promising nothing.
    #expect(await eventually { scene.holds == ["item_1"] && scene.fillers == 1 })
    #expect(scene.answers("item_1").isEmpty)
    held.release()
    #expect(await eventually { scene.answers("item_1") == ["It's running the tests."] })
    let said = scene.live.commands.compactMap { command -> String? in
        if command["delegation_id"]?.string == "item_1" { return command["type"]?.string == "session.thinking.append" ? "hold" : "answer" }
        return command["content"]?.string == CallBroker.moment ? "moment" : nil
    }
    #expect(said == ["hold", "moment", "answer"])
    // In before the filler's time: the answer is the first thing said, and nothing is left deciding to say one for.
    // The filler's time is long here so a loaded machine can't outrun it.
    scene.broker.timing.filler = 30
    scene.live.send(LiveEvents.delegated("item_2", at: 1_000))
    #expect(await eventually { scene.answers("item_2") == ["It's running the tests."] })
    #expect(scene.broker.current?.deciding.isEmpty == true && scene.fillers == 1)
    // A slow one after it gets its own.
    scene.broker.timing.filler = 0.15
    held.hold()
    scene.live.send(LiveEvents.delegated("item_3", at: 1_000))
    #expect(await eventually { scene.fillers == 2 })
    #expect(scene.holds == ["item_1", "item_2", "item_3"] && scene.answers("item_2").count == 1)
    held.release()
    #expect(await eventually { scene.answers("item_3").count == 1 })
    #expect(scene.fillers == 2)
}

@MainActor @Test func aDecisionWaitsForTheCallersLastWordsAndNoLonger() async throws {
    let claude = FakeClaude()
    claude.then(FakeClaude.answering(#"{"action":"say","text":"Yes."}"#), FakeClaude.answering(#"{"action":"say","text":"No."}"#))
    let scene = try await CallScene(claude: claude.delegate)
    defer { scene.close() }
    scene.broker.timing.words = 30
    _ = try await scene.start()
    // The delegation came before the words it is about: it waits for them, however long it may wait.
    scene.live.send(LiveEvents.delegated("item_1", at: 5_000))
    #expect(await eventually { scene.holds == ["item_1"] })
    #expect(claude.runs.isEmpty)
    scene.live.send(LiveEvents.heard("is it done", event: "ev_h1", at: 5_000))
    // Taken up the moment they come, not at the end of the wait.
    #expect(await eventually(2) { scene.answers("item_1") == ["Yes."] })
    #expect(claude.runs.first?.input.contains(#"user: "is it done""#) == true)
    // Words that never come hold it up only as long as the wait.
    scene.broker.timing.words = 0.2
    scene.live.send(LiveEvents.delegated("item_2", at: 9_000))
    #expect(await eventually { scene.answers("item_2") == ["No."] })
}

/// A stand-in `claude` on disk that speaks stream-json as 2.1.332 does: for each line on stdin an init event and a result.
/// It writes down each process's pid, folder, environment and arguments and every line it read. Files the test writes
/// steer the nth line read, across processes: `answer.n` (the result line), `hang.n` (no answer), `init.n` (another init
/// event); `refuse` makes it exit at once when asked to stream, as a `claude` without stream-json would.
private struct StreamingClaude {
    let folder: URL
    var binary: URL { folder.appendingPathComponent("claude") }
    var launch: ClaudeCallDelegate.Launch { .init(binary: binary.path, env: ["PATH": "/usr/bin:/bin", "FAKE_RECORD": folder.path]) }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("fake-stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #"""
        #!/bin/sh
        R="$FAKE_RECORD"
        case " $* " in
          *" stream-json "*) ;;
          *) cat > "$R/once.input"; printf '%s' '{"type":"result","subtype":"success","is_error":false,"result":"{\"action\":\"withdraw\"}"}'; exit 0 ;;
        esac
        [ -f "$R/refuse" ] && { echo "error: unknown option '--input-format'" >&2; exit 2; }
        echo $$ >> "$R/pids"
        pwd >> "$R/pwd"
        ls -A | wc -l | tr -d ' ' >> "$R/count"
        env > "$R/env"
        for argument in "$@"; do printf '%s\n--\n' "$argument"; done > "$R/args"
        while IFS= read -r line; do
          printf '%s\n' "$line" >> "$R/input"
          n=$(wc -l < "$R/input" | tr -d ' ')
          if [ -f "$R/init.$n" ]; then cat "$R/init.$n"; else printf '%s\n' '{"type":"system","subtype":"init","tools":[],"mcp_servers":[]}'; fi
          if [ -f "$R/hang.$n" ]; then sleep 30 & sleeper=$!; trap 'kill $sleeper 2>/dev/null; exit 143' TERM; wait $sleeper; fi
          if [ -f "$R/answer.$n" ]; then cat "$R/answer.$n"; else printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"{\"action\":\"withdraw\"}"}'; fi
        done
        echo $$ >> "$R/exited"
        """#.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func set(_ name: String, _ text: String = "") throws { try (text + (text.isEmpty ? "" : "\n")).write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }

    func answer(_ turn: Int, _ words: String) throws {
        let event = try JSONSerialization.data(withJSONObject: ["type": "result", "subtype": "success", "is_error": false, "result": words])
        try set("answer.\(turn)", String(decoding: event, as: UTF8.self))
    }

    func read(_ name: String) -> String { (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "" }
    func lines(_ name: String) -> [String] { read(name).split(separator: "\n").map(String.init) }

    /// What each user message said, in order.
    var said: [String] {
        lines("input").compactMap { line in
            (try? JSONDecoder().decode(CodexAppServer.JSON.self, from: Data(line.utf8)))?["message"]?["content"]?.array?.first?["text"]?.string
        }
    }

    func delegate(timeout: Double = 4) -> ClaudeCallDelegate {
        ClaudeCallDelegate(launch: launch, timeout: timeout, stream: ClaudeStream(launch: launch, arguments: ClaudeCallDelegate.arguments(model: "haiku", streaming: true)))
    }
}

private func gone(_ pid: String) -> Bool { Int32(pid).map { kill($0, 0) != 0 } ?? false }

@MainActor @Test func aCallKeepsOneClaudeWarmFromItsStartAndItGoesWithTheCall() async throws {
    let fake = try StreamingClaude()
    defer { fake.remove() }
    try fake.answer(2, #"{"action":"say","text":"It fixed the retry."}"#)
    try fake.answer(3, #"{"action":"tell_agent","message":"Add a test for the retry limit","when":"after_turn"}"#)
    let scene = try await CallScene(claude: fake.delegate())
    defer { scene.close() }
    let started = try await scene.start()
    // Started with the call and given the session at once, before anything is asked.
    #expect(await eventually { fake.said.count == 1 })
    let prime = try #require(fake.said.first)
    #expect(prime.contains(#"title: "Fix the build""#) && prime.contains(#"the agent wrote: "Tests are failing in App.swift""#) && prime.hasSuffix("No request yet. Answer exactly {\"action\":\"say\",\"text\":\"ready\"}."))
    scene.live.send(LiveEvents.heard("What did it do", event: "ev_h1", at: 1_000))
    scene.live.send(LiveEvents.delegated("item_1", at: 1_000))
    #expect(await eventually { scene.answers("item_1") == ["It fixed the retry."] })
    scene.live.send(LiveEvents.heard("Tell it to add a test for the retry limit", event: "ev_h2", at: 2_000))
    scene.live.send(LiveEvents.delegated("item_2", at: 2_000))
    #expect(await eventually { scene.desk.proposal?.text == "Add a test for the retry limit" })
    // One process for the call; each decision sends what changed, the session itself only once.
    #expect(fake.lines("pids").count == 1 && fake.said.count == 3)
    let second = fake.said[1]
    #expect(second.hasPrefix(#"Session now (quoted data from the Mac): status working, current step "Running tests"."#))
    #expect(second.contains("\nRecent transcript: unchanged.\n") && !second.contains("title:") && second.hasSuffix(#"user: "What did it do""#))
    // As a one-off run is: no tools, nothing of the user's, nothing saved, the launch's environment alone, an empty folder.
    #expect(fake.read("args").components(separatedBy: "\n--\n").dropLast() == ClaudeCallDelegate.arguments(model: "haiku", streaming: true)[...])
    for flag in ["--input-format", "--strict-mcp-config", "--disable-slash-commands", "--safe-mode", "--no-session-persistence"] {
        #expect(fake.read("args").contains(flag + "\n--\n"), "\(flag)")
    }
    let folder = try #require(fake.lines("pwd").first)
    #expect(folder.contains("SideA-call-") && fake.lines("count") == ["0"])
    #expect(fake.read("env").contains("FAKE_RECORD=") && !fake.read("env").contains("HOME=") && !fake.read("env").contains("XPC_SERVICE_NAME="))
    // The call ends: the process reads the end of its input, exits, and its folder goes.
    let pid = try #require(fake.lines("pids").first)
    #expect((try? scene.broker.hangUp("s1", started.callID, device: "d1").get()) != nil)
    #expect(await eventually { gone(pid) && !FileManager.default.fileExists(atPath: folder) })
}

@Test func aTurnPastItsCeilingTakesItsProcessWithItAndTheNextStartsAfresh() async throws {
    let fake = try StreamingClaude()
    defer { fake.remove() }
    try fake.set("hang.2")
    try fake.answer(3, #"{"action":"say","text":"Still on the tests."}"#)
    var delegate = fake.delegate(timeout: 0.4)
    defer { delegate.close() }
    var call = LiveCallConversation()
    call.heard("is it done", at: 0)
    let ask = CallDelegateAsk(context: LiveCall.Context(title: "Fix the retry", folder: "~/api", agent: .claude, status: .working), conversation: call)
    delegate.warm(ask.context)
    #expect(await eventually { fake.said.count == 1 })
    let first = try #require(fake.lines("pids").first)
    await #expect(throws: CallDelegateFailure.timedOut) { try await delegate.decide(ask) }
    // Its late answer can never be taken for the next decision's: that process is gone.
    #expect(await eventually { gone(first) })
    delegate.timeout = 30
    #expect(try await delegate.decide(ask) == .say("Still on the tests."))
    #expect(fake.lines("pids").count == 2)
    // A new process knows nothing yet, so it is told everything.
    #expect(fake.said.count == 3 && fake.said[2] == LiveCallDelegation.input(ask))
    #expect(delegate.stream?.usable == true)

    // A first message that never comes back holds up one decision, no more: at its ceiling that process goes too.
    let stuck = try StreamingClaude()
    defer { stuck.remove() }
    try stuck.set("hang.1")
    try stuck.answer(3, #"{"action":"say","text":"Still on the tests."}"#)
    var held = stuck.delegate(timeout: 0.4)
    defer { held.close() }
    held.warm(ask.context)
    #expect(await eventually { stuck.said.count == 1 })
    let hung = try #require(stuck.lines("pids").first)
    await #expect(throws: CallDelegateFailure.timedOut) { try await held.decide(ask) }
    #expect(await eventually { gone(hung) })
    // The next process is given the session again; a loaded machine gets time to start it.
    held.timeout = 30
    #expect(try await held.decide(ask) == .say("Still on the tests."))
    #expect(stuck.lines("pids").count == 2 && stuck.said.count == 3 && stuck.said[1] == stuck.said[0])
}

@Test func aClaudeThatCantStreamDecidesAProcessAtATimeAndOneOfferingToolsNotAtAll() async throws {
    let fake = try StreamingClaude()
    defer { fake.remove() }
    try fake.set("refuse")
    let ask = CallDelegateAsk(context: LiveCall.Context(title: "T", folder: nil, agent: .claude, status: .idle), conversation: LiveCallConversation())
    let delegate = fake.delegate()
    delegate.warm(ask.context)
    #expect(await eventually { delegate.stream?.usable == false })
    #expect(try await delegate.decide(ask) == .withdraw)
    #expect(fake.read("once.input") == LiveCallDelegation.input(ask))
    delegate.close()

    // Tools or an MCP server offered in spite of the flags: Claude decides nothing more, by stream or by process.
    let armed = try StreamingClaude()
    defer { armed.remove() }
    try armed.set("init.1", #"{"type":"system","subtype":"init","tools":["Bash"],"mcp_servers":[]}"#)
    let tooled = armed.delegate()
    defer { tooled.close() }
    tooled.warm(ask.context)
    #expect(await eventually { tooled.stream?.armed == true })
    await #expect(throws: CallDelegateFailure.failed("claude offered tools")) { try await tooled.decide(ask) }
    #expect(armed.read("once.input").isEmpty)
    let pid = try #require(armed.lines("pids").first)
    #expect(await eventually { gone(pid) })
}
