import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// Whether Side A may answer is the hook; where a request shows is the notch, a phone, the window or a banner. No test
/// here starts Python or an agent: `testBridge` stands in for the bridge.
@MainActor @Suite(.serialized) struct AgentConnectionTests {
    final class Bridge {
        var calls: [[String]] = []
        var failure: BridgeFailure?
    }

    private func store(claude: Bool = false, codex: Bool = false) -> (AccountStore, Bridge) {
        let store = AccountStore.forTest(), bridge = Bridge()
        store.island.installed = [.claude: claude, .codex: codex]
        store.island.isOn = { false }
        store.island.bannersShow = { false }
        store.testBridge = { args in
            bridge.calls.append(args)
            if let failure = bridge.failure { throw failure }
            guard args.first == "island", args.count > 1 else { return Data("{}".utf8) }
            if args[1] == "trust" { return Data(#"{"codexMail":"review"}"#.utf8) }
            let agent = args.last ?? ""
            return try JSONEncoder().encode([agent: args[1] == "on"])
        }
        return (store, bridge)
    }

    private func waiting(_ agent: String = "claude", since: Double = 100, for what: String = "permission prompt") -> LiveSession {
        LiveSession(pid: 99_990_001, sessionID: "one", name: nil, title: "Fix the login test", cost: nil, cwd: "/Users/you/studio", status: .waiting,
                    waitingFor: what, since: since, agent: agent)
    }

    /// Asked after Side A was connected.
    private var later: Double { Date().timeIntervalSince1970 + 60 }

    private func pending(_ agent: String, headless: Bool = false, hosted: String? = nil, handBack: Bool = true) throws -> Island.Pending {
        var message: [String: Any] = ["v": 1, "agent": agent, "headless": headless,
                                      "request": ["session_id": "one", "cwd": "/Users/you/studio", "tool_name": "Bash", "tool_input": ["command": "npm test"]]]
        if let hosted { message["hosted"] = hosted }
        let request = try #require(IslandRequest(message: JSONSerialization.data(withJSONObject: message)))
        return Island.Pending(connection: nil, request: request, title: "Fix the login test", account: nil,
                              handBackAt: handBack ? Date().addingTimeInterval(IslandHold.terminal) : nil)
    }

    @Test func aWaitingSessionOffersToConnectAndWritesNothingUntilThen() async {
        let (store, bridge) = store()
        store.sessions.live = [waiting()]
        #expect(store.sessions.connection(waiting()) == .missing(.claude))
        #expect(bridge.calls.isEmpty)

        #expect(await store.sessions.connect(.claude) == nil)
        #expect(bridge.calls == [["island", "on", "--agent", "claude"]])
        #expect(store.island.installed[.claude] == true)
        // The request asked before connecting can't come here; the next one can.
        #expect(store.sessions.connection(waiting()) == .next(.claude))
        #expect(store.sessions.connection(waiting(since: later)) == nil)
    }

    @Test func nothingIsOfferedBeforeTheHooksAreReadOrWhenNobodyAsks() {
        let (store, _) = store()
        store.island.installed = [:]
        #expect(store.sessions.connection(waiting()) == nil)
        store.island.installed = [.claude: false]
        let working = LiveSession(pid: 1, sessionID: "two", name: nil, title: nil, cost: nil, cwd: nil, status: .busy, waitingFor: nil, since: 1, agent: "claude")
        #expect(store.sessions.connection(working) == nil)
    }

    /// The hooks carry neither, so connecting would promise an answer that never comes here.
    @Test func aCodexQuestionAndAClaudeDialogOfferNoConnection() {
        let (store, _) = store()
        #expect(store.sessions.connection(waiting("codex")) == nil)
        #expect(store.sessions.connection(waiting(for: "dialog open")) == nil)
    }

    /// Codex is at work to its own list while its hook waits for Side A.
    @Test func aSessionWhoseRequestSideAHoldsIsListedAsWaiting() throws {
        let (store, _) = store(codex: true)
        store.sessions.live = [LiveSession(pid: 99_990_001, sessionID: "one", name: nil, title: nil, cost: nil, cwd: "/Users/you/studio", status: .busy,
                                           waitingFor: nil, since: 100, agent: "codex")]
        #expect(store.sessions.listed.waiting.isEmpty && store.sessions.listed.working.count == 1)
        store.island.pending = [try pending("codex")]
        #expect(store.sessions.listed.waiting.count == 1 && store.sessions.listed.working.isEmpty)
    }

    /// Its hook has no time of its own to go back, and would hold every tool call for half a minute.
    @Test func anAntigravityRequestNobodyCanSeeGoesBackAtOnce() async throws {
        let (store, _) = store()
        let item = try pending("antigravity", handBack: false)
        store.island.pending = [item]
        store.island.handBackUnseen()
        #expect(await eventually { store.island.resolved[item.id]?.by == .handedBack })
    }

    @Test func configureTurnsTheSwitchOnSave() async throws {
        let (store, bridge) = store()
        var draft = ProviderEditorDraft(try #require(store.providers.instance("claude")))
        draft.instance.accentHex = "#112233"
        // Not pressed, or pressed back to where it was: Claude Code's settings are left alone.
        #expect(try await store.save(draft, answers: nil) == nil)
        #expect(try await store.save(draft, answers: false) == nil)
        #expect(bridge.calls.isEmpty && store.providers.instance("claude")?.accentHex == "#112233")

        store.sessions.live = [waiting()]
        #expect(try await store.save(draft, answers: true) == nil)
        #expect(bridge.calls.first == ["island", "on", "--agent", "claude"])
        // As after Connect: what it already asks is answered in its terminal, and the session says so.
        #expect(store.sessions.connection(waiting()) == .next(.claude))
    }

    @Test func turningOnTheNotchAlsoSaysWhereToAnswerWhatIsAlreadyAsked() async {
        let (store, _) = store()
        store.sessions.live = [waiting()]
        await store.setIsland(.claude, "on")
        #expect(store.sessions.connection(waiting()) == .next(.claude))
        #expect(store.sessions.connection(waiting(since: later)) == nil)
    }

    @Test func configureSavesNothingWhenPartOfItFails() async throws {
        let (store, bridge) = store()
        let saved = try #require(store.providers.instance("claude"))
        var draft = ProviderEditorDraft(saved)
        draft.instance.accentHex = "#112233"
        bridge.failure = BridgeFailure(message: "Side A: it said no.")
        #expect(try await store.save(draft, answers: true) != nil)
        #expect(store.providers.instance("claude") == saved)

        bridge.calls = []
        draft.variables = [.init(name: "not a name", value: "1")]
        await #expect(throws: (any Error).self) { _ = try await store.save(draft, answers: true) }
        #expect(bridge.calls.isEmpty && store.providers.instance("claude") == saved)
    }

    @Test(arguments: [IslandAgent.claude, .codex, .antigravity]) func aSearchForTheSwitchLandsOnItsAgent(_ agent: IslandAgent) throws {
        let row = AccountStore.forTest().landing(for: .answers(agent))
        #expect(row == (agent == .antigravity ? .antigravityProvider : .builtInProviders(agent.provider)))
        #expect(row.tab == SettingsRow.answers(agent).tab)
    }

    @Test func aLockedSettingsFileIsNamed() throws {
        let home = TestRoots.make(), folder = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("settings.json")
        try Data("{}".utf8).write(to: file)
        let error = BridgeFailure(message: "Side A: it said no.")
        #expect(ConnectionProblem(.claude, error, home: home).message == "Side A: it said no.")

        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        let locked = ConnectionProblem(.claude, error, home: home)
        #expect(locked.file == file)
        #expect(locked.message.hasSuffix(".claude/settings.json. Check that the file isn't locked."))
    }

    @Test func theNotchAndTheLastPhoneLeaveTheHooks() async throws {
        let (store, bridge) = store(claude: true, codex: true)
        store.island.settingChanged()
        store.remote.devicesChanged()
        store.remote.setEnabled(false)
        await settle()
        #expect(!bridge.calls.contains { $0.starts(with: ["island", "off"]) })
        #expect(store.island.installed[.claude] == true && store.island.installed[.codex] == true)
    }

    @Test func aCodexRequestNobodyCanSeeGoesBackAtOnce() async throws {
        let (store, _) = store(codex: true)
        let codex = try pending("codex"), claude = try pending("claude", handBack: false)
        store.island.pending = [codex, claude]
        store.island.handBackUnseen()
        #expect(await eventually { store.island.resolved[codex.id]?.by == .handedBack })
        // Claude Code keeps its own prompt open, so its request waits for whoever opens the window.
        #expect(store.island.pending.map(\.id) == [claude.id])
    }

    @Test(arguments: ["window", "notch", "banner"]) func aCodexRequestSomebodyCanSeeStays(_ place: String) async throws {
        let (store, _) = store(codex: true)
        switch place {
        case "window": store.sessionsOpen = true
        case "notch": store.island.isOn = { true }
        default: store.island.bannersShow = { true }
        }
        store.island.pending = [try pending("codex")]
        store.island.handBackUnseen()
        await settle()
        #expect(store.island.pending.count == 1)
    }

    @Test func aHostedCodexRequestWithNoTabWaitsForTheWindow() async throws {
        let (store, _) = store(codex: true)
        store.island.pending = [try pending("codex", hosted: "sa-1")]
        store.island.handBackUnseen()
        await settle()
        #expect(store.island.pending.count == 1)
    }
}
