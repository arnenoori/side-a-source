import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@MainActor
struct ProvidersSettingsTests {
    @Test func editsKeepStableIDsAndInvalidateOnlyRuntimeState() async throws {
        let root = TestRoots.make()
        let model = ProvidersController(root: root, demo: true)
        var instance = ProviderInstance(id: "agent-one", driver: .acp, displayName: "First Agent", command: "example-agent")
        #expect(try model.save(instance) == .runtime)
        await model.test(instance)
        let status = try #require(model.probes[instance.id])
        let runtime = model.runtimeKey(for: instance.id)
        instance.displayName = "Renamed"
        instance.accentHex = "#547AC0"
        #expect(try model.save(instance) == .presentation)
        #expect(model.probes[instance.id] == status)
        #expect(model.runtimeKey(for: instance.id) == runtime)
        instance.args = ["acp"]
        #expect(try model.save(instance) == .runtime)
        #expect(model.probes[instance.id] == nil)
        #expect(model.runtimeKey(for: instance.id) != runtime)
        #expect(ProvidersController(root: root, demo: true).instance(instance.id) == instance)
        try model.setEnabled(false, for: instance)
        #expect(model.instance(instance.id)?.enabled == false)
        try model.remove(instance)
        #expect(ProvidersController(root: root, demo: true).instance(instance.id) == nil)
        #expect(model.instances.filter { ProvidersController.agent(for: $0.id) != nil }.count == 3)
    }

    @Test func secretsStayScopedAndNeverAppearInProviderJSON() throws {
        let root = TestRoots.make()
        let secrets = MemoryProviderSecrets()
        let model = ProvidersController(root: root, secrets: secrets)
        func withSecret(_ id: String, ref: String) -> ProviderInstance {
            ProviderInstance(id: id, driver: .acp, displayName: id, command: "/bin/sh",
                             environment: [ProviderEnvVar(name: "API_TOKEN", secretRef: ref, sensitive: true)])
        }
        let first = withSecret("first", ref: "first:API_TOKEN")
        let second = withSecret("second", ref: "second:API_TOKEN")
        try model.save(first, secretValues: ["first:API_TOKEN": "fixture-first-value"])
        try model.save(second, secretValues: ["second:API_TOKEN": "fixture-second-value"])
        #expect(try model.launchConfig(first).environment?["API_TOKEN"] == "fixture-first-value")
        #expect(try model.launchConfig(second).environment?["API_TOKEN"] == "fixture-second-value")
        #expect(throws: ProviderIssue.self) { try model.save(withSecret("first", ref: "second:API_TOKEN")) }
        let file = root.appendingPathComponent("providers.json")
        let json = try String(contentsOf: file, encoding: .utf8)
        #expect(json.contains("first:API_TOKEN") && !json.contains("fixture-first-value") && !json.contains("fixture-second-value"))
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600)
        try model.remove(first)
        #expect(secrets.secret(for: "first:API_TOKEN") == nil)
        #expect(secrets.secret(for: "second:API_TOKEN") == "fixture-second-value")
    }

    @Test func aProbeReadsTheHandshakeAndReapsItsChild() async throws {
        let root = TestRoots.make()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pidFile = root.appendingPathComponent("probe-pid")
        let model = ProvidersController(root: root, secrets: MemoryProviderSecrets())
        let handshake = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentInfo":{"name":"fixture","version":"1.2.3"},"authMethods":[{"id":"fixture","name":"Fixture Login"}]}}"#
        let script = #"echo $$ > "$1"; read -r input; printf '%s\n' "$0"; read -r input"#
        let command = ProviderInstance(id: "fixture", driver: .acp, displayName: "Fixture", command: "/bin/sh",
                                       args: ["-c", script, handshake, pidFile.path])
        let result = await model.probe(command)
        #expect(result.state == .success(version: "1.2.3", auth: ["Fixture Login"]))
        let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func optionsExposeAntigravityAndCurrentProviderPresentation() async throws {
        let store = AccountStore.forTest()
        var custom = try #require(store.providers.instance("opencode"))
        custom.displayName = "OpenCode Team"
        #expect(try store.providers.save(custom) == .presentation)
        let request = HTTPRequest(method: "GET", target: "/v1/options", path: ["v1", "options"], query: [:], headers: HTTPHeaders([]), body: Data())
        let result = await RemoteRoutes.route(request, RemoteServer.Caller(device: "d1", connection: 1), store.remote)
        #expect(result.status == 200)
        let options = try JSONDecoder().decode(OptionsList.self, from: result.body)
        let agy = try #require(options.agents.first { $0.agent == .antigravity })
        #expect(agy.installed && agy.signedIn == true && !agy.models.isEmpty)
        #expect(options.providers?.first { $0.id == "antigravity" }?.version == "1.5.24")
        let stamp = try #require(options.providers?.first { $0.id == custom.id })
        #expect(stamp.name == custom.displayName && stamp.supportsACP)
        #expect(RemoteController.capabilities.contains(.providers))
    }

    @Test func antigravityAccountsUseTheBridgeWithoutJoiningRotation() async throws {
        let store = AccountStore.forTest()
        store.checksLogins = true
        let id = try #require(store.addAccount(name: "Studio", email: "studio-agy@example.com", provider: .antigravity))
        var calls: [String] = []
        store.testBridge = { args in
            #expect(args.dropFirst().first == id)
            let action = args.first ?? ""
            calls.append(action)
            switch action {
            case "status":
                return Data(#"{"loggedIn":true,"email":"studio-agy@example.com","authMethod":"oauth-personal"}"#.utf8)
            case "usage":
                return try JSONEncoder().encode(AccountUsage(windows: [UsageWindow(id: "gemini-5h", label: "Gemini 5h", percent: 42, resetsAt: nil)]))
            default:
                return Data()
            }
        }
        #expect(await store.signIn(id))
        #expect(calls == ["login", "status", "usage"])
        #expect(store.usage[id]?.windows.first?.percent == 42)
        let account = try #require(store.config.accounts.first { $0.id == id })
        #expect(account.ready && !account.allowAuto && account.provider == .antigravity)
        await store.signOut(id)
        #expect(calls.last == "logout")
        #expect(store.usage[id] == nil)
    }

    @Test func unsupportedLaunchesAndRotationNeverReachTheBridge() async throws {
        let store = AccountStore.forTest()
        let agy = try #require(store.config.accounts.first { $0.provider == .antigravity })
        var custom = Account(name: "Custom", ready: true, allowAuto: true, provider: .custom)
        custom.providerID = "work-acp"
        store.config.accounts.append(custom)
        store.testBridge = { args in
            Issue.record("Unexpected bridge command \(args.first ?? "")")
            throw ProviderIssue("Unexpected command")
        }
        let commands = SessionCommands(store: store)
        await #expect(throws: SessionCommands.Failure.self) {
            try await commands.start(StartHosted(cwd: store.root.path, agent: .antigravity, resume: "agy-conversation", fork: true), origin: "test")
        }
        await #expect(throws: SessionCommands.Failure.self) {
            try await commands.start(StartHosted(cwd: store.root.path, agent: .custom, providerID: "work-acp"), origin: "test")
        }
        await #expect(throws: BridgeFailure.self) { try await store.bridgeSwap("mac", agy.id, share: false) }
        await #expect(throws: BridgeFailure.self) { try await store.bridgeSwap("mac", custom.id, share: false) }
        #expect(!store.nextMoves(now: Date().timeIntervalSince1970).contains { [agy.id, custom.id].contains($0.id) })
        #expect(Hosting.promptFlags(.antigravity, prompt: "Check the docs") == ["-i", "Check the docs"])
    }

    @Test func demoShowsProviderRowsWithoutRunningCommandsOrUsingKeychain() async throws {
        let store = AccountStore.forTest()
        let agy = try #require(store.config.accounts.first { $0.provider == .antigravity })
        #expect(store.usage[agy.id]?.windows.count == 6)
        #expect(store.providerDependency(.antigravity).version == "1.5.24")
        #expect(store.providers.instances.map(\.id) == ["claude", "codex", "antigravity", "opencode", "work-acp"])
        let catalog = try await store.providers.catalog()
        #expect(catalog.search("opencode").count == 1)
        let fake = ProviderInstance(id: "fake", driver: .acp, displayName: "Fake", command: "no-such-command")
        #expect(await store.providers.probe(fake).state == .success(version: "1.1.48", auth: []))
        #expect(store.providers.secrets is MemoryProviderSecrets)
        #expect(!FileManager.default.fileExists(atPath: store.root.appendingPathComponent("providers.json").path))
    }
}
