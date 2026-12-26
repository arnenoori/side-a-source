import Foundation
@testable import SideA
import Testing

/// Sessions started in Side A run in Side A's own tmux, with "Keep Terminal sessions running" and Remote both off.
@MainActor @Suite(.serialized) struct StartInSideATests {
    /// A private tmux server and a stand-in for `claude`; the person's server and the real agents are never started.
    @Test(.enabled(if: ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].contains(where: FileManager.default.isExecutableFile(atPath:))))
    func aSessionRunsInSideAWithBothSwitchesOff() async throws {
        let fixture = try HostedFixture()
        defer { fixture.stop() }
        let store = AccountStore.forTest()
        store.hosted = HostedSessions(root: fixture.root, environment: fixture.environment, bridge: fixture.bridge)
        #expect(!store.hostTerminal && !store.remote.on)

        await store.syncHosting()
        #expect(store.hosted.available)
        let name = try await store.hosted.start(.init(agent: .claude, cwd: fixture.base.appendingPathComponent("app").path, mode: .new(model: nil)))
        #expect(await eventually { store.hosted.sessions.contains { $0.name == name } })
        store.hosted.stop()
    }

    /// Settings › Providers can name another binary, a profile and variables; a session in Side A runs with them too.
    @Test func aSessionRunsWithWhatProvidersSays() throws {
        var provider = try #require(AccountStore.forTest().providers.instance("claude"))
        let plain = try HostedSessions.configured(provider)
        #expect(plain.launcher.isEmpty && plain.agent.isEmpty)

        provider.command = "/opt/tools/claude-next"
        provider.args = ["--verbose"]
        provider.profileDirectory = "/Users/you/work"
        provider.environment = [.init(name: "REGION", value: "eu")]
        let own = try HostedSessions.configured(provider)
        #expect(own.launcher == ["--command", "/opt/tools/claude-next", "--env", "\(provider.profileEnvVarName)=/Users/you/work", "--env", "REGION=eu"])
        #expect(own.agent == ["--verbose"])

        provider.environment = [.init(name: "TOKEN", value: "", secretRef: "ref")]
        #expect(throws: HostedError.self) { try HostedSessions.configured(provider) }
    }

    @Test func theDemoLeavesThePersonsServerAlone() async {
        let store = AccountStore.forTest()
        var asked: [[String]] = []
        store.testBridge = { args in asked.append(args); throw BridgeFailure(message: "recorded") }
        await store.syncHosting()
        #expect(asked.isEmpty)
    }

    @Test func openInTheTerminalStartsUntickedAndIsRemembered() throws {
        // Saved by an earlier build, which ticked the box itself.
        let earlier = try JSONDecoder().decode(SessionPrefs.Start.self, from: Data(#"{"folder":"/Users/you/studio","agent":"claude","terminal":true}"#.utf8))
        #expect(!earlier.terminal)
        #expect(earlier.folder == "/Users/you/studio")

        var chosen = earlier
        chosen.terminal = true
        let again = try JSONDecoder().decode(SessionPrefs.Start.self, from: JSONEncoder().encode(chosen))
        #expect(again.terminal)
    }
}
