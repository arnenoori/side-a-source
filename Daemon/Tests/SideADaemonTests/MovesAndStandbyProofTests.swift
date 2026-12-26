import Crypto
import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

private struct TransferState: Hashable {
    var source = MoveJournal.Step.prepared
    var target: MoveJournal.Step?
}

private enum TransferEdge: CaseIterable {
    case hold, offer, stage, send, ask, start, fail, abort, settle
}

private struct TransferTrace {
    let id = "mv-abcdef"
    var source = MoveJournal()
    var target = MoveJournal()
    var model = TransferState()

    init() {
        source.begin(.init(id: id, role: .source, session: "session", agent: "claude", peer: "alex", peerName: "alex",
                           step: .prepared, at: 1, login: "you"))
    }

    mutating func apply(_ edge: TransferEdge) {
        switch edge {
        case .hold:
            let allowed = model.source == .prepared
            #expect(source.advance(id, to: .held, at: 2) == allowed)
            if allowed { model.source = .held }
        case .offer:
            guard model.source == .held else { return }
            let allowed = model.target == nil || model.target == .staging
            #expect(target.receive(.init(id: id, role: .destination, session: "session", agent: "claude",
                                        peer: "you", peerName: "you", step: .staging, at: 2)) == allowed)
            if allowed { model.target = .staging }
        case .stage:
            let allowed = model.target == .staging
            #expect(target.staged(id, folder: "/tmp/app", name: "alex", at: 3) == allowed)
            if allowed { model.target = .staged }
        case .send:
            guard model.target == .staged else { return }
            let allowed = model.source == .held
            #expect(source.advance(id, to: .sent, at: 4) == allowed)
            if allowed { model.source = .sent }
        case .ask:
            if model.source == .sent {
                let advanced = source.advance(id, to: .committing, at: 5)
                #expect(advanced)
                model.source = .committing
            }
            guard [.committing, .unknown, .away, .returned].contains(model.source) else { return }
            switch model.target {
            case .staged:
                #expect(target.commit(id, at: 5) == .start)
                model.target = .starting
            case .starting: #expect(target.commit(id, at: 5) == .starting)
            case .live: #expect(target.commit(id, at: 5) == .alreadyLive)
            default: #expect(target.commit(id, at: 5) == .refused)
            }
        case .start, .fail:
            guard model.target == .starting else { return }
            if edge == .start {
                target.carry(id, login: source[id]?.login)
                let started = target.started(id, at: 6)
                #expect(started)
                model.target = .live
            } else {
                target.failed(id, at: 6)
                model.target = .discarded
            }
        case .abort:
            let abort = target.abort(id, session: "session", agent: "claude", peer: "you", peerName: "you", at: 6)
            if [.starting, .live].contains(model.target) { #expect(!abort.dropped) }
            else { model.target = .discarded }
        case .settle:
            guard [.committing, .unknown].contains(model.source) else { return }
            // Querying an unknown move writes a tombstone before saying it never ran.
            if model.target == nil { apply(.abort) }
            let rolledBack = source.settle(id, peerSays: target.status(id), at: 7)
            switch model.target {
            case .live: #expect(!rolledBack); model.source = .away
            case .discarded: #expect(rolledBack); model.source = .returned
            default: #expect(!rolledBack); model.source = .unknown
            }
        }
        #expect(source[id]?.step == model.source && target[id]?.step == model.target)
        if model.target == .live {
            #expect(!source.ownership(of: "session").mayRun)
            #expect(target[id]?.login == "you")
        } else {
            #expect(target[id]?.login == nil)
        }
    }
}

@Test func moveJournalExploresReorderedAndRepeatedHandoverEdges() {
    var queue = [TransferTrace()]
    var seen: Set<TransferState> = [TransferState()]
    var index = 0
    while index < queue.count {
        let live = queue[index]
        index += 1
        for edge in TransferEdge.allCases {
            var next = live
            next.apply(edge)
            if seen.insert(next.model).inserted { queue.append(next) }
        }
    }
    #expect(seen.contains(TransferState(source: .away, target: .live)))
    #expect(seen.contains(TransferState(source: .returned, target: .discarded)))
    #expect(seen.contains(TransferState(source: .unknown, target: .starting)))
}

@Test func moveNamesAndUnreadablePolicyFailClosed() throws {
    let dir = try temporaryDirectory("move-proof")
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let store = FileSecretStore(directory: dir)
    try MoveSettings.save(.init(accepts: true, includesEnv: true, standby: "alex"), to: store)
    #expect(MoveSettings.load(store).standby == "alex")
    for corrupt in ["{", "null", #"{"accepts":"true"}"#] {
        try store.write(MoveSettings.file, Data(corrupt.utf8))
        #expect(MoveSettings.load(store) == .init(accepts: false))
    }
    for (value, move, checkpoint, conversation) in [
        ("mv-0123ab", true, false, true),
        ("sb-0123abcdef", false, true, true),
        ("../alex", false, false, false),
        ("mv-ABCDEF", false, false, true),
        ("you/alex", false, false, false),
        ("", false, false, false),
    ] {
        #expect(DaemonMoves.wellFormed(move: value) == move)
        #expect(DaemonMoves.wellFormed(checkpoint: value) == checkpoint)
        #expect(DaemonMoves.wellFormed(conversation: value) == conversation)
    }
}


struct Machine {
    let name: String
    let hostID = "host-" + UUID().uuidString.lowercased()
    let home: URL
    let state: URL
    let socket: String
    /// One line for each time the stand-in agent started here.
    let starts: URL
    let book: AccountBook
    var settings: SessionServices.Settings
    let hooks = MoveHooks()
    /// A relay the daemon holds its tunnel to; none unless a test sets one.
    var relay: RelayConfig?
    var landing: URL { home.appendingPathComponent("Side A") }
    var ownFolder: URL { home.appendingPathComponent(".claude") }

    static var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    static var available: Bool {
        guard Run.which("tmux") != nil, Run.which("python3") != nil, Run.which("git") != nil else { return false }
        return FileManager.default.fileExists(atPath: repository.appendingPathComponent("bridge/sidea_bridge.py").path)
    }

    init(_ name: String, projects: [String] = []) throws {
        self.name = name
        // Resolved, as the CLI and tmux report the folders a session runs in.
        home = URL(fileURLWithPath: DaemonMoves.real(try temporaryDirectory("mv").path))
        state = home.appendingPathComponent("state")
        socket = home.appendingPathComponent("t.sock").path
        starts = home.appendingPathComponent("starts.jsonl")
        // Nothing of the session running these tests: its Claude Code, Codex and Side A settings would point the agents,
        // the bridge and git at the real ones.
        var environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !["CLAUDE", "CODEX", "ANTHROPIC", "SIDE_A", "SIDEAD", "GIT_"].contains { key.hasPrefix($0) }
        }
        environment["HOME"] = home.path
        environment["SIDE_A_TMUX_SOCKET"] = socket
        environment["SIDEAD_BRIDGE"] = Self.repository.appendingPathComponent("bridge").path
        environment["FAKE_CLAUDE_WORK"] = "0.3"
        environment["FAKE_CLAUDE_STARTS"] = starts.path
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["TERM"] = "xterm-256color"
        let book = AccountBook(state: state, home: home)
        environment["SIDEAD_CLAUDE_DIRS_FILE"] = book.foldersFile.path
        var settings = SessionServices.Settings(root: home.appendingPathComponent("root"), projects: projects)
        settings.environment = environment
        settings.agents[.claude] = "python3 \(Self.repository.appendingPathComponent("Daemon/Tests/Fixtures/fake-claude-live.py").path)"
        settings.poll = .milliseconds(300)
        settings.accountEnvironment = { [accounts = AccountsService(book: book)] in await accounts.environment(for: $0) }
        settings.moves = hooks
        self.book = book
        self.settings = settings
    }

    /// Signs `folder` (this computer's own Claude folder unless given) in to Claude Code as `email`, the way Claude Code
    /// leaves it: `.credentials.json`, and who it is in `.claude.json`.
    @discardableResult
    func signIn(_ email: String, folder: URL? = nil) throws -> Data {
        let folder = folder ?? ownFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let login = Data(#"{"claudeAiOauth":{"accessToken":"test-access-\#(UUID().uuidString)","refreshToken":"test-refresh","expiresAt":4102444800000,"subscriptionType":"max"}}"#.utf8)
        try login.write(to: folder.appendingPathComponent(".credentials.json"))
        let record = folder == ownFolder ? home.appendingPathComponent(".claude.json") : folder.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"emailAddress":"\#(email)"}}"#.utf8).write(to: record)
        return login
    }

    func git(_ arguments: [String], in folder: URL) async throws {
        let result = await Run.process(try #require(Run.which("git")), ["-C", folder.path] + arguments, environment: settings.environment)
        try #require(result.status == 0, "git \(arguments.first ?? ""): \(result.errors)")
    }

    /// A repository with one commit, a tracked file changed since and a file git doesn't know yet.
    func project(_ name: String = "app") async throws -> URL {
        let folder = home.appendingPathComponent("work/\(name)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await git(["init", "-q", "-b", "main"], in: folder)
        try Data("one\n".utf8).write(to: folder.appendingPathComponent("README.md"))
        try await git(["add", "README.md"], in: folder)
        try await git(["-c", "user.name=you", "-c", "user.email=you@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "First"], in: folder)
        try Data("one\ntwo\n".utf8).write(to: folder.appendingPathComponent("README.md"))
        try Data("not committed\n".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        return folder
    }

    /// The times the stand-in agent was started here to continue `conversation`.
    func resumes(_ conversation: String) -> Int {
        let text = (try? String(contentsOf: starts, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").filter { $0.contains("\"--resume\", \"\(conversation)\"") }.count
    }

    func cleanUp() async {
        if let tmux = Run.which("tmux") { _ = await Run.process(tmux, ["-S", socket, "kill-server"], environment: settings.environment) }
        // What ran here may still be writing as it ends, which makes a removal fail.
        #expect(await eventually { (try? FileManager.default.removeItem(at: home)) != nil })
    }
}

/// A computer while its daemon runs.
struct Running {
    let machine: Machine
    let daemon: SideADaemon
    let sessions: SessionServices
    let service: MoveServices
    var moves: DaemonMoves { service.moves }
    var engine: SessionEngine { sessions.engine }

    /// Starts a hosted session in `folder` with `prompt` and waits until it has answered and is idle.
    func host(_ folder: URL, prompt: String, account: StoredAccount? = nil) async throws -> LiveRow {
        var start = HostedTmux.Start(agent: .claude, cwd: folder.path, mode: .new(model: nil))
        start.arguments = Hosting.arguments(.claude, start.mode)
        start.prompt = prompt
        if let account {
            start.environment = ["CLAUDE_CONFIG_DIR": account.configDir]
            start.account = account.id
        }
        let name = try await engine.tmux.start(start)
        var row: LiveRow?
        let answered = await eventually(30) {
            row = await engine.live().first { $0.hosted == name && $0.id != nil && $0.status == .idle }
            return row.map { transcript(of: $0, account: account)?.contains("Echo: \(prompt)") == true } ?? false
        }
        #expect(answered)
        // Idle again after the answer was written, not before the prompt was read.
        #expect(await eventually(10) { await engine.live().contains { $0.hosted == name && $0.status == .idle } })
        return try #require(await engine.live().first { $0.hosted == name })
    }

    func transcript(of row: LiveRow, account: StoredAccount? = nil) -> String? {
        guard let id = row.id, let cwd = row.cwd else { return nil }
        let folder = account.map { URL(fileURLWithPath: $0.configDir) } ?? machine.ownFolder
        let slug = cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined()
        return try? String(contentsOf: folder.appendingPathComponent("projects/\(slug)/\(id).jsonl"), encoding: .utf8)
    }

    func running(_ conversation: String) async -> LiveRow? { await engine.live().first { $0.id == conversation } }
}

func withComputers<T>(_ machines: [Machine], _ body: ([Running]) async throws -> T) async throws -> T {
    var running: [Running] = []
    func stopAll() async {
        for computer in running {
            do { try await computer.daemon.stop() } catch { Issue.record(error) }
        }
        for machine in machines { await machine.cleanUp() }
    }
    do {
        for machine in machines { running.append(try await start(machine)) }
        let result = try await body(running)
        await stopAll()
        return result
    } catch {
        await stopAll()
        throw error
    }
}

/// A daemon for `machine` on port 0 (or `port`), with its sessions and moves; again on the same state folder after a stop.
func start(_ machine: Machine, port: Int = 0) async throws -> Running {
    let location = try #require(BridgeLocation.find(environment: machine.settings.environment))
    let sessions = try #require(SessionServices(settings: machine.settings, location: location))
    let service = MoveServices(state: machine.state, sessions: sessions, book: machine.book, landing: machine.landing,
                               repositories: machine.settings.projects, location: location, settleEvery: .seconds(3600), standbyEvery: .seconds(3600))
    var config = DaemonConfig(paths: DaemonPaths(state: machine.state))
    config.port = port
    config.discover = false
    config.relay = machine.relay
    config.os = .linux
    config.name = machine.name
    config.hostID = machine.hostID
    let daemon = try SideADaemon(config: config, services: CombinedServices([sessions, service]))
    try await daemon.start()
    return Running(machine: machine, daemon: daemon, sessions: sessions, service: service)
}

/// `a` links to `b` as a Mac does: it pairs with `b` as a computer (someone at `b` confirms the digits), keeps the token,
/// and sends `b` the way back.
@discardableResult
func link(_ a: Running, to b: Running) async throws -> PairResponse {
    let client = FakePhone(name: a.machine.name, capabilities: [.computer, .moves])
    let pin = b.daemon.identity.spkiHash
    let paired = try await client.pair(with: b.daemon, pin: pin)
    _ = try await a.moves.link(paired: paired, endpoints: b.daemon.hello(paired: true).endpoints, pin: pin, secret: client.secret,
                               confirm: client.biometric.rawRepresentation, unlock: client.unlock.rawRepresentation)
    return paired
}

private func call(_ connection: TestConnection, _ method: String, _ path: String, token: String, body: Data = Data(), key: String? = nil,
                  confirm: String? = nil) async throws -> Answer {
    var headers = ["Authorization": "Bearer \(token)", "Content-Type": "application/json"]
    if let key { headers["Idempotency-Key"] = key }
    if let confirm { headers[ConfirmSignature.header] = confirm }
    return try await connection.request(method, path, headers: headers, body: body)
}

/// A link that loses the answer to `commit`: the request arrives and runs, the reply never comes back.
private struct BreakingPeer: MovePeer {
    let inner: any MovePeer
    let breaks: URL
    var id: String { inner.id }
    var name: String { inner.name }
    func offer(_ offer: MoveOffer) async throws -> MoveAnswer { try await inner.offer(offer) }
    func part(_ move: String, _ name: String, _ index: Int, _ data: Data) async throws { try await inner.part(move, name, index, data) }
    func stage(_ move: String, _ stage: MoveStage) async throws -> MoveState { try await inner.stage(move, stage) }
    func commit(_ move: String, _ commit: MoveCommit) async throws -> MoveState {
        do { try FileManager.default.removeItem(at: breaks) } catch { Issue.record(error) }
        return try await inner.commit(move, commit)
    }
    func abort(_ move: String) async throws -> MoveState { try await inner.abort(move) }
    func state(_ move: String) async throws -> MoveState { try await inner.state(move) }
}

struct StallingPeer: MovePeer {
    let inner: any MovePeer
    var id: String { inner.id }
    var name: String { inner.name }
    func offer(_ offer: MoveOffer) async throws -> MoveAnswer { try await inner.offer(offer) }
    func part(_ move: String, _ name: String, _ index: Int, _ data: Data) async throws { try await inner.part(move, name, index, data) }
    func stage(_ move: String, _ stage: MoveStage) async throws -> MoveState { try await inner.stage(move, stage) }
    func commit(_ move: String, _ commit: MoveCommit) async throws -> MoveState { throw PeerFailure.noAnswer }
    func abort(_ move: String) async throws -> MoveState { try await inner.abort(move) }
    func state(_ move: String) async throws -> MoveState { try await inner.state(move) }
}
/// One after another: side by side they load the machine enough that the ones which count on a turn's timing fail now and then.
@Suite(.serialized, .enabled(if: Machine.available)) struct MoveTests {
    @Test func aLoginGoesWithTheSessionAndIsTakenBackWhenTheStartFails() async throws {
        var source = try Machine("build-box")
        let target = try Machine("spare-box")
        try target.signIn("you@example.com")
        let work = try source.book.add("Work")
        let login = try source.signIn("alex@example.com", folder: URL(fileURLWithPath: work.configDir))
        let credentials = URL(fileURLWithPath: work.configDir).appendingPathComponent(".credentials.json")
        let folder = try await source.project()
        source.settings.projects = [folder.path]
        try await withComputers([source, target]) { computers in
            let (a, b) = (computers[0], computers[1])
            try await link(a, to: b)
            let row = try await a.host(folder, prompt: "on the work account", account: work)
            let conversation = try #require(row.id)
            #expect(await a.engine.tmux.account(of: try #require(row.hosted)) == work.id)

            // The other computer is signed in to another account, so the login goes along, and when the session can't
            // start there it is deleted there and put back here, and the session runs here again on it.
            await a.moves.set(peers: { BreakingPeer(inner: LinkedPeer($0), breaks: b.machine.landing) })
            await #expect(throws: MoveFailure.self) { try await a.moves.move(conversation, to: "spare-box") }
            #expect(b.machine.book.load().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: b.machine.book.folders.appendingPathComponent("work").path))
            #expect(await b.running(conversation) == nil)
            #expect(FileManager.default.contents(atPath: credentials.path) == login)
            var again: LiveRow?
            #expect(await eventually(30) { again = await a.running(conversation); return again?.status == .idle })
            #expect(await a.engine.tmux.account(of: try #require(again?.hosted)) == work.id)
            #expect(await a.moves.journal.all.first { $0.session == conversation }?.step == .returned)

            // Now it starts: the login is stored there in an account of its own, and gone from here.
            await a.moves.set(peers: { LinkedPeer($0) })
            let moved = try await a.moves.move(conversation, to: "spare-box")
            #expect(moved.account == "alex@example.com")
            let stored = try #require(b.machine.book.load().first)
            #expect(stored.email == "alex@example.com" && stored.name == "Work")
            let arrived = URL(fileURLWithPath: stored.configDir).appendingPathComponent(".credentials.json")
            #expect(FileManager.default.contents(atPath: arrived.path) == login)
            #expect(try FileManager.default.attributesOfItem(atPath: arrived.path)[.posixPermissions] as? Int == 0o600)
            let there = try #require(await b.running(conversation))
            #expect(await b.engine.tmux.account(of: try #require(there.hosted)) == stored.id)
            #expect(b.transcript(of: there, account: stored)?.contains("Echo: on the work account") == true)
            #expect(!FileManager.default.fileExists(atPath: credentials.path))
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: a.machine.home.appendingPathComponent("root/runtime/moves/logins").path)) ?? []).isEmpty)
            // This computer's own login was never touched.
            #expect(FileManager.default.fileExists(atPath: b.machine.ownFolder.appendingPathComponent(".credentials.json").path))

            // It goes back. The record of its arrival there goes with it, and the computer it first came from, asking late,
            // still hears that the login was stored there.
            _ = try await b.moves.move(try #require(there.hosted), to: "build-box")
            #expect(await b.moves.incoming[moved.id] == nil)
            #expect(await b.moves.state(moved.id).account == "alex@example.com")
            #expect(try await b.moves.commit(moved.id).account == "alex@example.com")
        }
    }

    @Test func aPhoneIsRefusedOnTheRoutesBetweenComputers() async throws {
        let machine = try Machine("spare-box")
        try await withComputers([machine]) { computers in
            let daemon = computers[0].daemon
            let phone = FakePhone()
            let pin = daemon.identity.spkiHash
            let paired = try await phone.pair(with: daemon, pin: pin)
            let connection = try await TestConnection.open(port: daemon.port, pin: pin)
            let offer = MoveOffer(id: "mv-0123456789", conversationID: UUID().uuidString.lowercased(), agent: .claude, project: "app", commits: [],
                                  from: MacInfo(id: "host-of-alex", name: "Mac mini"))
            let link = ComputerLink(mac: MacInfo(id: "host-of-alex", name: "Mac mini"), endpoints: Endpoints(tailnet: "127.0.0.1:9"), serverKeyHash: pin,
                                    token: "test-token", deviceID: "device-of-alex", deviceSecret: "test-secret")
            let refused: [(String, String, Data)] = [
                ("POST", "/v1/moves", try JSONEncoder().encode(offer)),
                ("POST", "/v1/moves/mv-0123456789/parts/manifest.json/0", Data("{}".utf8)),
                ("POST", "/v1/moves/mv-0123456789/stage", try JSONEncoder().encode(MoveStage(parts: []))),
                ("POST", "/v1/moves/mv-0123456789/commit", Data("{}".utf8)),
                ("POST", "/v1/moves/mv-0123456789/abort", Data("{}".utf8)),
                ("GET", "/v1/moves/mv-0123456789", Data()),
                ("POST", "/v1/computers", try JSONEncoder().encode(link)),
                ("DELETE", "/v1/computers/host-of-alex", Data()),
            ]
            for (index, (method, path, body)) in refused.enumerated() {
                let answer = try await call(connection, method, path, token: paired.token, body: body, key: "phone-\(index)")
                #expect(answer.status == 403 && answer.errorCode == "not_computer", "\(method) \(path)")
            }
            #expect(await computers[0].moves.journal.all.isEmpty)
            #expect(await computers[0].moves.links.all.isEmpty)
            // What a phone may ask.
            #expect(try await call(connection, "GET", "/v1/computers", token: paired.token).json(ComputerList.self).computers.isEmpty)
            #expect(try await call(connection, "GET", "/v1/moves", token: paired.token).json(MoveList.self).moves.isEmpty)
            await connection.close()
        }
    }

    @Test func aLinkedComputerSpeaksOnlyForItself() async throws {
        let source = try Machine("build-box"), target = try Machine("spare-box")
        try target.signIn("you@example.com")
        try await withComputers([source, target]) { computers in
            let (a, b) = (computers[0], computers[1])
            try await link(a, to: b)
            let peer = LinkedPeer(try #require(await a.moves.links.computer(b.machine.hostID)))
            // An offer naming another sender than the computer this token is linked as.
            let someone = MacInfo(id: "host-of-alex", name: "Mac mini", os: .macos)
            let offer = MoveOffer(id: "mv-0123456789", conversationID: UUID().uuidString.lowercased(), agent: .claude, project: "app", commits: [], from: someone)
            await #expect(throws: MoveFailure.refused("That move names another computer as its sender.")) { try await peer.offer(offer) }
            #expect(await b.moves.journal.all.isEmpty)

            // Its device may link again as the computer it is, never as another one or as the computer it is calling.
            let kept = try #require(await b.moves.links.computer(a.machine.hostID))
            func claim(as mac: MacInfo, device: String) -> ComputerLink {
                ComputerLink(mac: mac, endpoints: kept.endpoints, serverKeyHash: kept.pin, token: kept.token, deviceID: device, deviceSecret: kept.deviceSecret)
            }
            await #expect(throws: MoveFailure.self) { try await peer.link(claim(as: someone, device: "device-claims-alex")) }
            await #expect(throws: MoveFailure.self) { try await peer.link(claim(as: b.daemon.me, device: "device-claims-itself")) }
            #expect(await b.moves.links.all.map(\.id) == [a.machine.hostID])
            #expect(await b.moves.links.computer(a.machine.hostID)?.token == kept.token)
            let relinked = try await peer.link(claim(as: a.daemon.me, device: kept.deviceID + "-again"))
            #expect(relinked.confirmKey != nil)
            #expect(await b.moves.links.all.map(\.id) == [a.machine.hostID])
            #expect(await b.daemon.devices.devices.filter(\.isComputer).map(\.computer) == [a.machine.hostID])

            // Unlinked, its way in closes even when the list of links can't be saved: a folder in its place refuses the file.
            let list = b.machine.state.appendingPathComponent("computers.json")
            try FileManager.default.removeItem(at: list)
            try FileManager.default.createDirectory(at: list, withIntermediateDirectories: false)
            await #expect(throws: (any Error).self) { try await b.moves.unlink(a.machine.hostID) }
            #expect(await !b.daemon.devices.devices.contains(where: \.isComputer))
        }
    }
}
private func ask(_ connection: TestConnection, _ method: String, _ path: String, token: String, body: Data = Data(), key: String? = nil,
                 confirm: String? = nil) async throws -> Answer {
    var headers = ["Authorization": "Bearer \(token)", "Content-Type": "application/json"]
    if let key { headers["Idempotency-Key"] = key }
    if let confirm { headers[ConfirmSignature.header] = confirm }
    return try await connection.request(method, path, headers: headers, body: body)
}

private func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

/// A checkpoint of no session at all: the four files `keep` checks, as a computer sends them. `damaged` lists a hash for
/// the bundle that isn't the one of what was sent.
private func checkpoint(_ id: String, of conversation: String, to peer: LinkedPeer, from me: MacInfo, at: Double = Date().timeIntervalSince1970,
                        damaged: Bool = false, keep: Bool = true) async throws {
    let offer = StandbyOffer(id: id, conversationID: conversation, agent: .claude, project: "app", title: "Old work", commits: [], from: me, at: at)
    _ = try await peer.standby(offer)
    let files: [(String, Data)] = [("manifest.json", Data(#"{"move":"\#(id)"}"#.utf8)),
                                   ("conversation.json", Data(#"{"session":"\#(conversation)","agent":"claude"}"#.utf8)),
                                   ("workspace.bundle", Data("bundle".utf8)), ("conversation.tar", Data("tar".utf8))]
    var parts: [MovePart] = []
    for (name, data) in files {
        try await peer.standbyPart(id, name, 0, data)
        parts.append(MovePart(name: name, sha256: hex(damaged && name == "workspace.bundle" ? Data("other".utf8) : data), size: data.count))
        if !keep { return }
    }
    try await peer.keep(id, MoveStage(parts: parts))
}

private func object(_ data: Data?) throws -> [String: Any] {
    let data = try #require(data)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

extension MoveTests {
    @Test func aCheckpointGoesToTheStandbyWhenATurnEndsOnlyWhenChangedAndAtMostOnceAMinuteAndIsContinuedThereAsAFork() async throws {
        var source = try Machine("build-box")
        let target = try Machine("spare-box")
        try source.signIn("you@example.com"); try target.signIn("you@example.com")
        let folder = try await source.project()
        source.settings.projects = [folder.path]
        // Long enough that the session reader sees each turn working, then idle.
        source.settings.environment["FAKE_CLAUDE_WORK"] = "2"
        try await withComputers([source, target]) { computers in
            let (a, b) = (computers[0], computers[1])
            try await link(a, to: b)
            let row = try await a.host(folder, prompt: "keep a copy")
            // The end of this turn is noticed now, not at a later look of the daemon's own, once a standby is chosen.
            await a.engine.lookAgain()
            let conversation = try #require(row.id)
            let name = try #require(row.hosted)
            // No standby chosen: nothing goes anywhere.
            await a.moves.checkpointAll()
            #expect(await b.moves.copies().isEmpty)

            let set = try object(await a.service.control("config", ["key": "standby", "value": "spare-box"]))
            #expect(set["ok"] as? Bool == true)
            #expect((set["settings"] as? [[String: String]])?.contains { $0["key"] == "standby" && $0["value"] == "spare-box" } == true)
            #expect(await a.moves.settings().standby == b.machine.hostID)
            // The copy is kept there before this computer is done with it: it notes when it went, then lets go of the ref
            // the capture made in the repository. A pass of its own still under way makes another one for that session
            // stand aside, so each step below starts once none is, and counts its minute from the time noted here.
            func quiet() async -> Bool { await eventually { await a.moves.checkpointing.isEmpty } }
            // Choosing it sends what there is. The next turn waits for that: begun before it, whether this copy goes, and
            // whether the turn is in it, would be a matter of which came first.
            #expect(await eventually(60) { await !b.moves.copies().isEmpty })
            #expect(await quiet())
            let chosen = try #require(await b.moves.kept.values.first)
            let chosenAt = try #require(await a.moves.sent.checkpoints[conversation]?.at)
            // A minute on, the end of a turn sends one, without waiting for the minute's pass.
            await a.moves.set(clock: { chosenAt + 61 })
            _ = await a.engine.tmux.run(["send-keys", "-t", HostedTmux.target(name), "-l", "and another"])
            _ = await a.engine.tmux.run(["send-keys", "-t", HostedTmux.target(name), "Enter"])
            #expect(await eventually(60) { await b.moves.kept.values.contains { $0.complete && $0.id != chosen.id } })
            #expect(await quiet())
            let first = try #require(await b.moves.kept.values.first)
            #expect(first.offer.conversationID == conversation && first.complete && first.offer.from.id == a.machine.hostID)
            #expect(await b.moves.copies().map(\.computerName) == ["build-box"])
            let sentAt = try #require(await a.moves.sent.checkpoints[conversation]?.at)
            // Where it went is written down here.
            #expect(FileManager.default.fileExists(atPath: a.machine.state.appendingPathComponent("standby-sent.json").path))

            // Again at once: within the minute, nothing goes.
            await a.moves.checkpointAll()
            #expect(await b.moves.kept.keys.sorted() == [first.id])
            // A minute on and unchanged: nothing goes.
            await a.moves.set(clock: { sentAt + 61 })
            #expect(await quiet())
            await a.moves.checkpointAll()
            #expect(await b.moves.kept.keys.sorted() == [first.id])
            // Changed: the new one replaces the old there.
            try Data("later\n".utf8).write(to: folder.appendingPathComponent("later.txt"))
            await a.moves.set(clock: { sentAt + 130 })
            #expect(await quiet())
            await a.moves.checkpointAll()
            let second = try #require(await b.moves.kept.values.first)
            #expect(await b.moves.kept.count == 1 && second.id != first.id)
            let held = b.machine.home.appendingPathComponent("root/runtime/moves/standby")
            #expect(!FileManager.default.fileExists(atPath: held.appendingPathComponent(first.id).path))
            // Nothing of the session here was touched, and no ref was left in the repository.
            #expect(await a.running(conversation)?.hosted == name)
            let refs = await Run.process(try #require(Run.which("git")), ["-C", folder.path, "for-each-ref", "--format=%(refname)"], environment: a.machine.settings.environment)
            #expect(!refs.output.contains(second.id) && !refs.output.contains(first.id), "\(refs.output)")

            // The phone sees it there and continues it, signed with Face ID.
            let phone = FakePhone()
            let pin = b.daemon.identity.spkiHash
            let token = try await phone.pair(with: b.daemon, pin: pin).token
            let connection = try await TestConnection.open(port: b.daemon.port, pin: pin)
            let hello = try await connection.request("GET", "/v1/hello", headers: ["Authorization": "Bearer \(token)"]).json(Hello.self)
            #expect(hello.capabilities.contains(.standby))
            let listed = try await ask(connection, "GET", "/v1/standby", token: token).json(StandbyList.self)
            #expect(listed.copies.map(\.conversationID) == [conversation] && listed.copies.first?.computer == a.machine.hostID)
            let subject = ConfirmMessage.subject(action: .copyStandby, target: conversation)
            #expect(try await ask(connection, "POST", "/v1/standby/\(conversation)/copy", token: token, key: "copy-1").status == 401)
            let unlockOnly = try phone.confirm(purpose: .action, subject: subject, macID: b.machine.hostID)
            #expect(try await ask(connection, "POST", "/v1/standby/\(conversation)/copy", token: token, key: "copy-2", confirm: unlockOnly).status == 401)
            let proof = try phone.confirm(purpose: .action, subject: subject, biometric: true, macID: b.machine.hostID)
            let copied = try await ask(connection, "POST", "/v1/standby/\(conversation)/copy", token: token, key: "copy-3", confirm: proof)
            #expect(copied.status == 201)
            let state = try copied.json(MoveState.self)
            #expect(state.status == .live && state.id == second.id)
            let landed = try #require(state.folder)
            #expect(try String(contentsOf: URL(fileURLWithPath: landed).appendingPathComponent("later.txt"), encoding: .utf8) == "later\n")
            // A fork: a conversation of its own that starts with everything said so far.
            var copy: LiveRow?
            #expect(await eventually(30) {
                copy = await b.engine.live().first { $0.hosted == state.session && $0.id != nil }
                return copy != nil
            })
            let forked = try #require(copy?.id)
            #expect(forked != conversation)
            #expect(await eventually(10) { copy.flatMap { b.transcript(of: $0) }?.contains("Echo: keep a copy") == true })
            let starts = (try? String(contentsOf: b.machine.starts, encoding: .utf8)) ?? ""
            #expect(starts.contains("\"--resume\", \"\(conversation)\", \"--fork-session\""), "\(starts)")
            #expect(await a.running(conversation) != nil)
            await connection.close()

            // Standby turned off while this daemon is stopped: the next one deletes what went there.
            try await a.daemon.stop()
            #expect(await DaemonCLI.config(DaemonPaths(state: a.machine.state), ["standby", "off"]) == 0)
            let again = try await start(a.machine)
            await again.moves.checkpointAll()
            #expect(await b.moves.kept.isEmpty)
            #expect(!((try? FileManager.default.contentsOfDirectory(atPath: held.path)) ?? []).contains { $0.hasPrefix("sb-") })
            let sent = await again.moves.sent
            #expect(sent.checkpoints.isEmpty && sent.owed.isEmpty)
            try await again.daemon.stop()
        }
    }

    @Test func aStandbyKeepsOnlyWhatALinkedComputerSendsChecksItAndCountsItsAgeFromArrival() async throws {
        let source = try Machine("build-box"), target = try Machine("spare-box")
        try target.signIn("you@example.com")
        try await withComputers([source, target]) { computers in
            let (a, b) = (computers[0], computers[1])
            try await link(a, to: b)
            let peer = LinkedPeer(try #require(await a.moves.links.computer(b.machine.hostID)))
            let me = a.daemon.me
            let held = b.machine.home.appendingPathComponent("root/runtime/moves/standby")
            // Ids are checked before they name anything.
            for (id, conversation) in [("sb-../../../etc", "c1"), ("SB-ABCDEF123", "c1"), ("mv-0123456789", "c1"), ("sb-12", "c1"), ("sb-xyz123456", "c1"),
                                       ("sb-0123456789", "../../escape"), ("sb-0123456788", "")] {
                let offer = StandbyOffer(id: id, conversationID: conversation, agent: .claude, project: "app", commits: [], from: me, at: 0)
                await #expect(throws: MoveFailure.self, "\(id) \(conversation)") { try await peer.standby(offer) }
            }
            await #expect(throws: MoveFailure.self) { try await peer.standbyPart("sb-../../x", "manifest.json", 0, Data("{}".utf8)) }
            await #expect(throws: MoveFailure.self) { try await peer.standbyPart("sb-0123456789", "../../x", 0, Data("{}".utf8)) }
            await #expect(throws: MoveFailure.self) { try await peer.keep("sb-zz", MoveStage(parts: [])) }
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: held.path)) ?? []).isEmpty)

            // Damaged on the way: nothing is kept.
            await #expect(throws: MoveFailure.refused("The checkpoint was damaged on the way.")) {
                try await checkpoint("sb-000000000001", of: "conversation-one", to: peer, from: me, damaged: true)
            }
            #expect(await b.moves.copies().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: held.appendingPathComponent("sb-000000000001").path))

            // Taken long ago by the sender's clock, it is as old as it has been here.
            try await checkpoint("sb-000000000002", of: "conversation-one", to: peer, from: me, at: 1000)
            await b.moves.dropOldCheckpoints()
            #expect(await b.moves.copies().map(\.conversationID) == ["conversation-one"])

            // A phone may look, and nothing else.
            let phone = FakePhone()
            let pin = b.daemon.identity.spkiHash
            let paired = try await phone.pair(with: b.daemon, pin: pin)
            let connection = try await TestConnection.open(port: b.daemon.port, pin: pin)
            let offer = StandbyOffer(id: "sb-000000000003", conversationID: "conversation-two", agent: .claude, project: "app", commits: [], from: me, at: 0)
            for (index, (method, path, body)) in [("POST", "/v1/standby", try JSONEncoder().encode(offer)),
                                                  ("POST", "/v1/standby/sb-000000000002/parts/manifest.json/0", Data("{}".utf8)),
                                                  ("POST", "/v1/standby/sb-000000000002/keep", try JSONEncoder().encode(MoveStage(parts: []))),
                                                  ("DELETE", "/v1/standby/all", Data()), ("DELETE", "/v1/standby/conversation-one", Data())].enumerated() {
                let answer = try await ask(connection, method, path, token: paired.token, body: body, key: "phone-\(index)")
                #expect(answer.status == 403 && answer.errorCode == "not_computer", "\(method) \(path)")
            }
            #expect(try await ask(connection, "GET", "/v1/standby", token: paired.token).json(StandbyList.self).copies.count == 1)

            // Another linked computer can neither add to what this one is sending nor delete what it sent.
            let other = FakePhone(name: "other-box", capabilities: [.computer, .moves])
            let otherToken = try await other.pair(with: b.daemon, pin: pin).token
            _ = try await peer.standby(offer)
            let part = try await ask(connection, "POST", "/v1/standby/sb-000000000003/parts/manifest.json/0", token: otherToken, body: Data("{}".utf8))
            #expect(part.status == 409 && part.errorCode == "move_refused")
            #expect(try await ask(connection, "DELETE", "/v1/standby/all", token: otherToken, key: "other-1").status == 204)
            #expect(await b.moves.copies().count == 1)
            await connection.close()

            // One still arriving when the daemon stops is gone when it starts; a whole one stays.
            try await peer.standbyPart("sb-000000000003", "manifest.json", 0, Data(#"{"move":"sb-000000000003"}"#.utf8))
            #expect(FileManager.default.fileExists(atPath: held.appendingPathComponent("sb-000000000003").path))
            try await b.daemon.stop()
            let again = try await start(b.machine)
            #expect(!FileManager.default.fileExists(atPath: held.appendingPathComponent("sb-000000000003").path))
            #expect(await again.moves.copies().map(\.conversationID) == ["conversation-one"])
            try await a.moves.links.update(b.machine.hostID) { $0.endpoints = Endpoints(tailnet: "127.0.0.1:\(again.daemon.port)") }
            let back = LinkedPeer(try #require(await a.moves.links.computer(b.machine.hostID)))

            // Thirty days after it arrived, by this computer's clock, it goes.
            let arrived = Date().timeIntervalSince1970
            await again.moves.set(clock: { arrived + 29 * 86_400 })
            await again.moves.dropOldCheckpoints()
            #expect(await again.moves.copies().count == 1)
            await again.moves.set(clock: { arrived + 31 * 86_400 })
            await again.moves.dropOldCheckpoints()
            #expect(await again.moves.copies().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: held.appendingPathComponent("sb-000000000002").path))

            // A computer that isn't accepting sessions keeps no checkpoints either, with the Mac's sentence.
            await again.moves.set(clock: { Date().timeIntervalSince1970 })
            #expect(await DaemonCLI.config(DaemonPaths(state: b.machine.state), ["accept-sessions", "off"]) == 0)
            await #expect(throws: MoveFailure.refused("spare-box isn't accepting sessions.")) {
                try await checkpoint("sb-000000000004", of: "conversation-three", to: back, from: me)
            }
            // Deleting a conversation it holds nothing of is no error.
            try await back.forget("conversation-none")
            try await again.daemon.stop()
        }
    }
}
