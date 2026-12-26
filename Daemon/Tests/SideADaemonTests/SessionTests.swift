import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

/// A real tmux and a real Python bridge, with a stand-in for Claude Code that registers itself and writes a transcript.
/// Skipped where there is no tmux or python3.
private struct Rig {
    let home: URL
    let work: URL
    let socket: String
    let settings: SessionServices.Settings
    let book: AccountBook

    static var repository: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    static var available: Bool {
        guard Run.which("tmux") != nil, Run.which("python3") != nil else { return false }
        return FileManager.default.fileExists(atPath: repository.appendingPathComponent("bridge/sidea_bridge.py").path)
    }

    init() throws {
        home = try temporaryDirectory("sh")
        work = home.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        socket = home.appendingPathComponent("t.sock").path
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        environment["SIDE_A_TMUX_SOCKET"] = socket
        environment["SIDEAD_BRIDGE"] = Self.repository.appendingPathComponent("bridge").path
        environment["FAKE_CLAUDE_WORK"] = "0.5"
        environment["TERM"] = "xterm-256color"
        var settings = SessionServices.Settings(root: home.appendingPathComponent("root"), projects: [work.path])
        settings.environment = environment
        let fake = Self.repository.appendingPathComponent("Daemon/Tests/Fixtures/fake-claude-live.py").path
        settings.agents[.claude] = "python3 \(fake)"
        settings.poll = .milliseconds(300)
        let book = AccountBook(state: home.appendingPathComponent("state"), home: home)
        settings.environment["SIDEAD_CLAUDE_DIRS_FILE"] = book.foldersFile.path
        settings.accountEnvironment = { [accounts = AccountsService(book: book)] in await accounts.environment(for: $0) }
        self.book = book
        self.settings = settings
    }

    func services() throws -> SessionServices {
        let location = try #require(BridgeLocation.find(environment: settings.environment))
        return try #require(SessionServices(settings: settings, location: location))
    }

    func cleanUp() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Run.which("tmux") ?? "/usr/bin/tmux")
        process.arguments = ["-S", socket, "kill-server"]
        // swiftlint:disable:next swallowed_try -- cleanup: with no tmux there is no server to stop.
        try? process.run()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: home)
    }
}


private func call(_ connection: TestConnection, _ method: String, _ path: String, token: String, body: Data = Data(), key: String? = nil, confirm: String? = nil) async throws -> Answer {
    var headers = ["Authorization": "Bearer \(token)", "Content-Type": "application/json"]
    if let key { headers["Idempotency-Key"] = key }
    if let confirm { headers[ConfirmSignature.header] = confirm }
    return try await connection.request(method, path, headers: headers, body: body)
}

@Test(.enabled(if: Rig.available)) func aPhoneStartsASessionRepliesAndReadsTheTranscript() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    try await withDaemon(services: try rig.services()) { daemon, _ in
        let phone = FakePhone()
        let pin = daemon.identity.spkiHash
        let paired = try await phone.pair(with: daemon, pin: pin)
        let connection = try await TestConnection.open(port: daemon.port, pin: pin)
        let token = paired.token
        let hello = try await connection.request("GET", "/v1/hello", headers: ["Authorization": "Bearer \(token)"]).json(Hello.self)
        #expect(hello.capabilities.contains(.hosted) && hello.capabilities.contains(.transcriptStream))

        let start = StartHosted(cwd: rig.work.path, agent: .claude, prompt: "hello fake")
        let body = try JSONEncoder().encode(start)
        let unsigned = try await call(connection, "POST", "/v1/hosted", token: token, body: body, key: "start-1")
        #expect(unsigned.status == 401 && unsigned.errorCode == "confirm_required")
        let signed = try phone.confirm(purpose: .settings, subject: try ConfirmMessage.subject(start: start))
        let started = try await call(connection, "POST", "/v1/hosted", token: token, body: body, key: "start-2", confirm: signed)
        #expect(started.status == 201)
        let hosted = try started.json(HostedSession.self)
        #expect(hosted.name.hasPrefix("sa-") && hosted.alive)

        var session: RemoteSession?
        #expect(await eventually(30) {
            guard let list = try? await call(connection, "GET", "/v1/sessions", token: token).json(SessionList.self) else { return false }
            session = list.sessions.first { $0.hosted == hosted.name && $0.conversationID != nil && $0.status == .idle }
            return session != nil
        })
        let live = try #require(session)
        #expect(live.abilities.contains(.type) && live.abilities.contains(.transcript))
        // tmux reports the folder with its links resolved (/tmp is /private/tmp on a Mac).
        #expect(live.cwd.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == rig.work.resolvingSymlinksInPath().path)

        func transcript() async throws -> TranscriptPage {
            try await call(connection, "GET", "/v1/sessions/\(live.id)/transcript", token: token).json(TranscriptPage.self)
        }
        #expect(await eventually(20) { ((try? await transcript())?.messages.count ?? 0) >= 2 })
        #expect(try await transcript().messages.last?.text == "Echo: hello fake")

        let socket = try await TestConnection.open(port: daemon.port, pin: pin)
        #expect(try await socket.upgrade("/v1/ws/events", token: token).status == 101)
        try await socket.send(text: String(decoding: try JSONEncoder().encode(ClientMessage.hello(epoch: nil, lastSeq: nil, capabilities: [.events])), as: UTF8.self))
        _ = try await socket.event(); _ = try await socket.event()
        try await socket.send(text: String(decoding: try JSONEncoder().encode(ClientMessage.subscribe(sessions: [live.id: nil])), as: UTF8.self))
        let reply = RemoteReply(text: "second one")
        let replyBody = try JSONEncoder().encode(reply)
        let refused = try await call(connection, "POST", "/v1/sessions/\(live.id)/reply", token: token, body: replyBody, key: "reply-1")
        #expect(refused.status == 401)
        let proof = try phone.confirm(purpose: .action, subject: try ConfirmMessage.subject(action: .reply, target: live.id, body: reply), biometric: true)
        let typed = try await call(connection, "POST", "/v1/sessions/\(live.id)/reply", token: token, body: replyBody, key: "reply-2", confirm: proof)
        #expect(typed.status == 200)
        #expect(try typed.json(ReplyResult.self).delivery == .typed)

        var appended = false
        // swiftlint:disable:next unbounded_poll_in_tests -- not a poll: `event()` blocks and the loop ends when the socket closes.
        while !appended, let event = try? await socket.event() {
            if event["type"] as? String == "transcript.append",
               let messages = (event["data"] as? [String: Any])?["messages"] as? [[String: Any]],
               messages.contains(where: { ($0["text"] as? String) == "Echo: second one" }) { appended = true }
        }
        #expect(appended)
        #expect(await eventually(10) { ((try? await transcript())?.messages.count ?? 0) == 4 })

        // A draft in the prompt: the reply is refused, never typed after it, and the draft stays as it was.
        let tmux = try #require(Run.which("tmux"))
        let pane = { await Run.process(tmux, ["-u", "-S", rig.socket, "capture-pane", "-p", "-e", "-J", "-t", "=\(hosted.name):"], timeout: 5).output }
        _ = await Run.process(tmux, ["-u", "-S", rig.socket, "send-keys", "-t", "=\(hosted.name):", "-l", "half a thought"], timeout: 5)
        #expect(await eventually(10) { Hosting.composer(.claude, screen: await pane()) == .text("half a thought") })
        let late = RemoteReply(text: "third one")
        let lateBody = try JSONEncoder().encode(late)
        let lateProof = try phone.confirm(purpose: .action, subject: try ConfirmMessage.subject(action: .reply, target: live.id, body: late), biometric: true)
        let busy = try await call(connection, "POST", "/v1/sessions/\(live.id)/reply", token: token, body: lateBody, key: "reply-3", confirm: lateProof)
        #expect(busy.status == 409 && busy.errorCode == "cannot_deliver", "\(busy.status) \(busy.errorCode ?? "")")
        #expect(Hosting.composer(.claude, screen: await pane()) == .text("half a thought"))
        #expect(try await transcript().messages.count == 4)

        let list = try await call(connection, "GET", "/v1/hosted", token: token).json(HostedList.self)
        #expect(list.hosted.map(\.name) == [hosted.name])
        let end = try phone.confirm(purpose: .action, subject: ConfirmMessage.subject(action: .endHosted, target: hosted.name))
        #expect(try await call(connection, "DELETE", "/v1/hosted/\(hosted.name)", token: token, key: "end-1", confirm: end).status == 204)
        #expect(await eventually(10) { ((try? await call(connection, "GET", "/v1/hosted", token: token).json(HostedList.self))?.hosted.isEmpty) == true })
        await socket.close(); await connection.close()
    }
}

@Test(.enabled(if: Rig.available)) func aSessionStartedOnAnotherAccountRunsInThatAccountsFolderAndIsStillSeen() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    let account = try rig.book.add("Second")
    try await withDaemon(services: try rig.services()) { daemon, _ in
        let phone = FakePhone()
        let pin = daemon.identity.spkiHash
        let paired = try await phone.pair(with: daemon, pin: pin)
        let connection = try await TestConnection.open(port: daemon.port, pin: pin)
        let token = paired.token
        let unknown = StartHosted(cwd: rig.work.path, agent: .claude, accountID: "nobody")
        let refused = try await call(connection, "POST", "/v1/hosted", token: token, body: try JSONEncoder().encode(unknown), key: "a-0",
                                     confirm: try phone.confirm(purpose: .settings, subject: try ConfirmMessage.subject(start: unknown)))
        #expect(refused.status == 404)
        let start = StartHosted(cwd: rig.work.path, agent: .claude, accountID: account.id, prompt: "on the second account")
        let started = try await call(connection, "POST", "/v1/hosted", token: token, body: try JSONEncoder().encode(start), key: "a-1",
                                     confirm: try phone.confirm(purpose: .settings, subject: try ConfirmMessage.subject(start: start)))
        #expect(started.status == 201)
        let hosted = try started.json(HostedSession.self)
        // Claude Code, given CLAUDE_CONFIG_DIR, keeps its registry and transcript there; the bridge still finds them.
        #expect(await eventually(30) {
            guard let list = try? await call(connection, "GET", "/v1/sessions", token: token).json(SessionList.self) else { return false }
            return list.sessions.contains { $0.hosted == hosted.name && $0.conversationID != nil && $0.status == .idle }
        })
        let registered = try FileManager.default.contentsOfDirectory(atPath: URL(fileURLWithPath: account.configDir).appendingPathComponent("sessions").path)
        #expect(registered.count == 1)
        #expect(!FileManager.default.fileExists(atPath: rig.home.appendingPathComponent(".claude/sessions").path)
                || ((try? FileManager.default.contentsOfDirectory(atPath: rig.home.appendingPathComponent(".claude/sessions").path)) ?? []).isEmpty)
        let sessions = try await call(connection, "GET", "/v1/sessions", token: token).json(SessionList.self)
        let live = try #require(sessions.sessions.first { $0.hosted == hosted.name })
        #expect(await eventually(10) {
            let page = try? await call(connection, "GET", "/v1/sessions/\(live.id)/transcript", token: token).json(TranscriptPage.self)
            return page?.messages.last?.text == "Echo: on the second account"
        })
        await connection.close()
    }
}

@Test(.enabled(if: Rig.available)) func aPhoneGetsExplicitRefusalsForUnsupportedProviderStarts() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    try await withDaemon(services: try rig.services()) { daemon, _ in
        let phone = FakePhone(), pin = daemon.identity.spkiHash
        let token = try await phone.pair(with: daemon, pin: pin).token
        let connection = try await TestConnection.open(port: daemon.port, pin: pin)
        let cases: [(StartHosted, String)] = [
            (StartHosted(cwd: rig.work.path, agent: .antigravity, resume: "conversation", fork: true), "Antigravity doesn't support forking."),
            (StartHosted(cwd: rig.work.path, agent: .custom, providerID: "custom-work"), "Custom providers require ACP"),
            (StartHosted(cwd: rig.work.path, agent: .unknown), "doesn't recognize that agent"),
            (StartHosted(cwd: rig.work.path, agent: .antigravity, accountID: "work"), "can't select an Antigravity account"),
            (StartHosted(cwd: rig.work.path, agent: .claude, providerID: "isolated"), "only starts its built-in provider instances"),
        ]
        for (index, item) in cases.enumerated() {
            let (request, message) = item
            let answer = try await call(connection, "POST", "/v1/hosted", token: token, body: JSONEncoder().encode(request), key: "refusal-\(index)")
            #expect(answer.status == 422 && answer.errorCode == "bad_request")
            #expect(try answer.json(ErrorBody.self).error.message.contains(message))
        }
        let options = try await call(connection, "GET", "/v1/options", token: token).json(OptionsList.self)
        #expect(options.agents.contains { $0.agent == .antigravity })
        #expect(options.providers == nil)
        let hosted = try await call(connection, "GET", "/v1/hosted", token: token).json(HostedList.self)
        #expect(hosted.hosted.isEmpty)
    }
}

#if os(Linux)
/// `claude` typed by hand in the user's own tmux: the phone's reply is typed there, and never over a draft or in copy mode.
@Test(.enabled(if: Rig.available)) func aPhoneRepliesToASessionInTheUsersOwnTmuxPane() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    let tmux = try #require(Run.which("tmux")), other = rig.home.appendingPathComponent("o,1.sock").path
    let fake = Rig.repository.appendingPathComponent("Daemon/Tests/Fixtures/fake-claude-live.py").path
    let own = { (arguments: [String]) in await Run.process(tmux, ["-u", "-S", other, "-f", "/dev/null"] + arguments, environment: rig.settings.environment, timeout: 10) }
    try await withDaemon(services: try rig.services()) { daemon, _ in
        let phone = FakePhone(), pin = daemon.identity.spkiHash, token = try await phone.pair(with: daemon, pin: pin).token
        let connection = try await TestConnection.open(port: daemon.port, pin: pin)
        #expect(await own(["new-session", "-d", "-s", "mine", "-c", rig.work.path, "python3 \(fake)"]).status == 0)
        func session() async -> RemoteSession? {
            (try? await call(connection, "GET", "/v1/sessions", token: token).json(SessionList.self))?.sessions.first { $0.conversationID != nil && $0.status == .idle }
        }
        #expect(await eventually(30) { await session()?.abilities.contains(.replyTyped) == true })
        let live = try #require(await session())
        #expect(live.hosted == nil && !live.abilities.contains(.end) && live.abilityReasons == nil)
        func reply(_ text: String, key: String) async throws -> Answer {
            let body = RemoteReply(text: text)
            let proof = try phone.confirm(purpose: .action, subject: try ConfirmMessage.subject(action: .reply, target: live.id, body: body), biometric: true)
            return try await call(connection, "POST", "/v1/sessions/\(live.id)/reply", token: token, body: try JSONEncoder().encode(body), key: key, confirm: proof)
        }
        func said() async -> [String] {
            (try? await call(connection, "GET", "/v1/sessions/\(live.id)/transcript", token: token).json(TranscriptPage.self))?.messages.compactMap(\.text) ?? []
        }
        #expect(try await reply("fix the retry", key: "o-1").json(ReplyResult.self).delivery == .typed)
        #expect(await eventually(20) { await said() == ["fix the retry", "Echo: fix the retry"] })
        #expect(await eventually(20) { await session() != nil })

        #expect(await own(["copy-mode", "-t", "mine"]).status == 0)
        #expect(try await reply("in copy mode", key: "o-2").errorCode == "cannot_deliver")
        #expect(await own(["send-keys", "-t", "mine", "-X", "cancel"]).status == 0)
        #expect(await own(["set", "-w", "-t", "mine", "synchronize-panes", "on"]).status == 0)
        #expect(try await reply("to every pane", key: "o-4").errorCode == "cannot_deliver")
        #expect(await own(["set", "-w", "-t", "mine", "synchronize-panes", "off"]).status == 0)
        #expect(await own(["send-keys", "-t", "mine", "-l", "half a thought"]).status == 0)
        #expect(await eventually(10) { Hosting.composer(.claude, screen: await own(["capture-pane", "-p", "-e", "-t", "mine"]).output) == .text("half a thought") })
        #expect(try await reply("over a draft", key: "o-3").errorCode == "cannot_deliver")
        #expect(await said() == ["fix the retry", "Echo: fix the retry"])
        await connection.close()
    }
    _ = await own(["kill-server"])
}
#endif

@Test func onlyAPaneOfTheUsersOwnServerIsTypedInto() {
    // 4242 is the tmux server, 41 the shell it started on terminal 34819, 42 the agent; 50 an editor in that pane, 60 the shell in its terminal.
    let processes = [41: "41 (bash) S 4242 41 41 34819 42 0", 42: "42 (node (x) y) S 41 42 41 34819 42 0", 43: "43 (claude) T 41 43 41 34819 42 0",
                     50: "50 (nvim) S 41 50 41 34819 50 0", 60: "60 (bash) S 50 60 60 34820 61 0", 61: "61 (claude) S 60 61 60 34820 61 0"]
    func pane(_ pid: Int, _ changes: [String: String] = [:], tty: String = "/dev/pts/3") -> OwnPane? {
        let environment = ["TMUX": "/tmp/tmux-1000/a,b,4242,0", "TMUX_PANE": "%7"].merging(changes) { $1 }
        return OwnPane(pid: pid, environment: environment, tty: tty) { processes[$0].flatMap(OwnPane.Stat.init) }
    }
    #expect(pane(42)?.socket == "/tmp/tmux-1000/a,b")
    #expect(pane(43) == nil, "stopped with Ctrl-Z")
    #expect(pane(61) == nil, "in an editor's own terminal, which inherits the pane's variables")
    #expect(pane(42, ["SIDE_A_HOSTED": "sa-app-1a2b"]) == nil)
    #expect(pane(42, ["TMUX": "/tmp/tmux-1000/sidea,4242,0"]) == nil)
    #expect(pane(42, ["TMUX": ""]) == nil)
}

/// The phone offers Quit only to a host that says `quit`, and it is the only way the app ends a session: without it a
/// session started from the phone could not be ended from the phone.
@Test(.enabled(if: Rig.available)) func aPhoneQuitsAHostedSessionAndOneInATerminalOfItsOwn() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    let tmux = try #require(Run.which("tmux")), other = rig.home.appendingPathComponent("o.sock").path
    try await withDaemon(services: try rig.services()) { daemon, _ in
        let phone = FakePhone(), pin = daemon.identity.spkiHash
        let paired = try await phone.pair(with: daemon, pin: pin), token = paired.token
        #expect(paired.hello.capabilities.contains(.quit))
        let connection = try await TestConnection.open(port: daemon.port, pin: pin)
        func sessions() async -> [RemoteSession] {
            (try? await call(connection, "GET", "/v1/sessions", token: token).json(SessionList.self))?.sessions.filter { $0.conversationID != nil && $0.status == .idle } ?? []
        }
        func quit(_ id: String) throws -> String { try phone.confirm(purpose: .action, subject: ConfirmMessage.subject(action: .quit, target: id)) }

        let start = StartHosted(cwd: rig.work.path, agent: .claude)
        let started = try await call(connection, "POST", "/v1/hosted", token: token, body: try JSONEncoder().encode(start), key: "q-0",
                                     confirm: try phone.confirm(purpose: .settings, subject: try ConfirmMessage.subject(start: start)))
        #expect(started.status == 201)
        #expect(await eventually(30) { await sessions().count == 1 })
        let hosted = try #require(await sessions().first)
        #expect(try await call(connection, "POST", "/v1/sessions/\(hosted.id)/quit", token: token, key: "q-1").errorCode == "confirm_required")
        // A clock that is off refuses every signature: the phone is told that rather than asked to unlock again.
        let early = try phone.confirm(purpose: .action, subject: ConfirmMessage.subject(action: .quit, target: hosted.id), at: Int(Date().timeIntervalSince1970) + 7_230)
        let skewed = try await call(connection, "POST", "/v1/sessions/\(hosted.id)/quit", token: token, key: "q-2", confirm: early)
        #expect(skewed.errorCode == "confirm_invalid")
        #expect(try skewed.json(ErrorBody.self).error.message.hasPrefix("This computer's clock is 2 h 0 min behind"))
        #expect(try await call(connection, "POST", "/v1/sessions/\(hosted.id)/quit", token: token, key: "q-3", confirm: try quit(hosted.id)).status == 204)
        #expect(await sessions().isEmpty)
        #expect(try await call(connection, "GET", "/v1/hosted", token: token).json(HostedList.self).hosted.isEmpty)
        #expect(try await call(connection, "POST", "/v1/sessions/\(hosted.id)/quit", token: token, key: "q-4", confirm: try quit(hosted.id)).errorCode == "session_not_found")

        // Not one the daemon started: SIGTERM, as the Mac does.
        let fake = Rig.repository.appendingPathComponent("Daemon/Tests/Fixtures/fake-claude-live.py").path
        let opened = await Run.process(tmux, ["-S", other, "-f", "/dev/null", "new-session", "-d", "-c", rig.work.path, "python3 \(fake)"],
                                       environment: rig.settings.environment, timeout: 10)
        #expect(opened.status == 0, "\(opened.errors)")
        #expect(await eventually(30) { await sessions().count == 1 })
        let own = try #require(await sessions().first)
        #expect(own.hosted == nil)
        func quitIdle(_ minutes: Int, key: String) async throws -> [SessionKey] {
            let body = QuitIdleRequest(olderThanMinutes: minutes)
            let proof = try phone.confirm(purpose: .action, subject: try ConfirmMessage.subject(action: .quitIdle, body: body))
            return try await call(connection, "POST", "/v1/sessions/quit-idle", token: token, body: try JSONEncoder().encode(body), key: key, confirm: proof).json(QuitIdleResult.self).quit
        }
        #expect(try await quitIdle(30, key: "i-0").isEmpty, "it has only just gone idle")
        #expect(try await quitIdle(0, key: "i-1") == [own.id])
        #expect(await sessions().isEmpty)
        await connection.close()
    }
    _ = await Run.process(tmux, ["-S", other, "kill-server"], timeout: 5)
}

/// Quit goes by what runs now. With nothing to read that from, a session last seen idle may be working by now.
@Test(.enabled(if: Rig.available)) func nothingIsQuitWhileTheSessionsCannotBeRead() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    let bridge = rig.home.appendingPathComponent("bridge-copy")
    try FileManager.default.copyItem(at: Rig.repository.appendingPathComponent("bridge"), to: bridge)
    var settings = rig.settings
    settings.environment["SIDEAD_BRIDGE"] = bridge.path
    let location = try #require(BridgeLocation.find(environment: settings.environment))
    let services = try #require(SessionServices(settings: settings, location: location))
    try await withDaemon(services: services) { daemon, _ in
        let phone = FakePhone(), pin = daemon.identity.spkiHash, token = try await phone.pair(with: daemon, pin: pin).token
        let connection = try await TestConnection.open(port: daemon.port, pin: pin)
        let start = StartHosted(cwd: rig.work.path, agent: .claude)
        #expect(try await call(connection, "POST", "/v1/hosted", token: token, body: try JSONEncoder().encode(start), key: "n-0",
                               confirm: try phone.confirm(purpose: .settings, subject: try ConfirmMessage.subject(start: start))).status == 201)
        #expect(await eventually(30) {
            (try? await call(connection, "GET", "/v1/sessions", token: token).json(SessionList.self))?.sessions.contains { $0.conversationID != nil && $0.status == .idle } == true
        })
        // The files first, or it is started again.
        try FileManager.default.removeItem(at: bridge)
        _ = await Run.process(try #require(Run.which("pkill")), ["-KILL", "-f", bridge.path], timeout: 10)
        // A look that had begun before can still be the last one that worked.
        #expect(await eventually(30) { await !services.engine.rowsAreFresh })
        let body = QuitIdleRequest(olderThanMinutes: 0)
        let proof = try phone.confirm(purpose: .action, subject: try ConfirmMessage.subject(action: .quitIdle, body: body))
        #expect(try await call(connection, "POST", "/v1/sessions/quit-idle", token: token, body: try JSONEncoder().encode(body), key: "n-1", confirm: proof).status == 503)
        #expect(await services.engine.tmux.list().contains { !$0.dead })
        await connection.close()
    }
}

/// The phone is told such a session is idle, and its Quit Idle for a project goes by what it is told: without the count of
/// jobs it ended the build the session had left running.
@Test func aBackgroundJobKeepsASessionFromQuittingAsIdle() throws {
    func row(_ status: String) throws -> LiveRow { try #require(LiveRow(["pid": 100, "agent": "claude", "id": "one", "status": status, "since": 1000])) }
    let job = try row("shell"), idle = try row("idle")
    #expect(!SessionEngine.quitsAsIdle(job, since: 2000) && LiveBuilder.session(job).backgroundTasks == 1)
    #expect(SessionEngine.quitsAsIdle(idle, since: 2000) && LiveBuilder.session(idle).backgroundTasks == nil)
}

@Test(.enabled(if: Rig.available)) func aPhoneMayStartInAFolderClaudeWasUsedInLatelyUnlessTheFoldersWereChosen() async throws {
    let rig = try Rig()
    defer { rig.cleanUp() }
    let api = rig.home.appendingPathComponent("api"), old = rig.home.appendingPathComponent("old"), gone = rig.home.appendingPathComponent("gone")
    for folder in [api, old] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let now = Date()
    for (folder, days) in [(api, 3.0), (old, 90), (gone, 1)] {
        let project = rig.home.appendingPathComponent(".claude/projects/-\(folder.lastPathComponent)")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let transcript = project.appendingPathComponent("a.jsonl")
        try Data("{\"type\":\"summary\"}\n{\"type\":\"user\",\"cwd\":\"\(folder.path)\"}\n".utf8).write(to: transcript)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400 - 60)], ofItemAtPath: transcript.path)
        let title = project.appendingPathComponent("b.jsonl")
        try Data("{\"type\":\"summary\"}\n".utf8).write(to: title)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)], ofItemAtPath: title.path)
    }
    let claude = rig.home.appendingPathComponent(".claude")
    func offered(_ recent: RecentFolders?) async throws -> [RemoteProject] {
        var settings = rig.settings
        settings.recent = recent
        let services = try #require(SessionServices(settings: settings, location: BridgeLocation.find(environment: settings.environment)))
        return await services.engine.projects()
    }
    let projects = try await offered(RecentFolders { [claude] })
    #expect(projects.map(\.path) == [rig.work.path, api.path])
    #expect(projects.last?.lastUsedAt.map { abs($0 - now.timeIntervalSince1970 + 3 * 86_400) < 5 } == true)
    #expect(try await offered(nil).map(\.path) == [rig.work.path])
}

/// tmux reads `-c` as a format and runs what is in `#(...)`. The folder the pane started in tells for certain: whether the
/// command itself gets to run is a race. The payload has no slash, which a name can't hold.
@Test(.enabled(if: Rig.available)) func aFolderIsNeverReadAsATmuxFormat() async throws {
    let rig = try Rig(); defer { rig.cleanUp() }
    // Settles the tmux the daemon uses, as the engine's start does.
    let bridge = Rig.repository.appendingPathComponent("bridge/sidea_bridge.py").path
    let python = try #require(Run.which("python3"))
    let installed = await Run.process(python, [bridge, "--root", rig.settings.root.path, "hosting", "install"], environment: rig.settings.environment, timeout: 30)
    #expect(installed.status == 0, Comment(rawValue: installed.errors))
    let tmux = HostedTmux(root: rig.settings.root, environment: rig.settings.environment, agents: rig.settings.agents)
    #expect(await tmux.prepare())
    for folder in ["pwn #(cd;touch PWNED)", "a#[fg=red]b", "C# notes", "#{pane_id}", "ends;"].map({ rig.work.appendingPathComponent($0) }) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = try await tmux.start(.init(agent: .claude, cwd: folder.path, mode: .new(model: nil)))
        #expect(await tmux.list().first { $0.name == name }?.cwd == folder.path)
        let started = await tmux.run(["list-panes", "-t", HostedTmux.target(name), "-F", "#{pane_start_path}"]).output.trimmingCharacters(in: .newlines)
        #expect(DaemonMoves.real(started) == DaemonMoves.real(folder.path))
    }
    #expect(!FileManager.default.fileExists(atPath: rig.home.appendingPathComponent("PWNED").path), "the folder name ran as a command")
    // tmux would end its command at a value that ends in ";".
    var start = HostedTmux.Start(agent: .claude, cwd: rig.work.path, mode: .new(model: nil))
    start.environment = ["SIDE_A_TEST": "ends;"]
    let name = try await tmux.start(start)
    #expect(await tmux.run(["show-environment", "-t", HostedTmux.target(name), "SIDE_A_TEST"]).output == "SIDE_A_TEST=ends;\n")
}
