import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// Sits at a prompt as an idle agent does, unless started with an effort it doesn't know: then it says so and exits, as a
/// CLI that rejects its options does a moment after tmux made its pane.
private let pickyAgent = """
#!/usr/bin/env python3
import os, sys, time
out = "__OUT__"
if "--effort" in sys.argv and sys.argv[sys.argv.index("--effort") + 1] == "turbo":
    sys.stdout.write("error: turbo is not an effort level\\n"); sys.stdout.flush(); sys.exit(1)
open(out + ".pid", "w").write(str(os.getpid()))
sys.stdout.write("idle\\n"); sys.stdout.flush()
while True:
    time.sleep(1)
"""

@MainActor @Test(.enabled(if: ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].contains { FileManager.default.isExecutableFile(atPath: $0) }))
func aRestartWhoseNewSessionStopsAsItStartsLeavesTheOldOneRunning() async throws {
    let fixture = try HostedFixture()
    try pickyAgent.replacingOccurrences(of: "__OUT__", with: fixture.submitted.path)
        .write(to: fixture.base.appendingPathComponent("bin/claude"), atomically: true, encoding: .utf8)
    let store = AccountStore(demo: true)
    store.hosted = HostedSessions(root: fixture.root, environment: fixture.environment, bridge: fixture.bridge)
    await store.hosted.install()
    do {
        try #require(store.hosted.available)
        let old = try await store.hosted.start(.init(agent: .claude, cwd: fixture.project.path, mode: .new(model: nil)))
        let pidFile = fixture.submitted.appendingPathExtension("pid")
        #expect(await eventually { FileManager.default.fileExists(atPath: pidFile.path) })
        let pid = try #require(Int(try String(contentsOf: pidFile, encoding: .utf8)))
        var live = LiveSession(pid: pid, sessionID: "a06442e2-3f6b-4a35-931a-a4599bfa8acd", name: nil, title: "Fix the login redirect", cost: nil,
                               cwd: fixture.project.path, status: .idle, waitingFor: nil, since: nil)
        live.hosted = old; live.agent = "claude"
        store.sessions.live = [live]

        let handoff = Handoff(goal: "Fix the login redirect", failed: "", next: "", lastMessages: "", cwd: fixture.project.path, project: "app")
        var failure: SessionCommands.Failure?
        do {
            _ = try await SessionCommands(store: store).restarted(WireBuilders.key(live), RestartRequest(handoff: handoff, effort: "turbo"), origin: "mac")
        } catch { failure = error }
        #expect(failure?.status == 409 && failure?.message.hasPrefix("Claude stopped as it started") == true, "\(String(describing: failure))")
        await store.hosted.refresh()
        #expect(store.hosted.sessions.map(\.name) == [old])
        #expect(ProcessCheck.alive(pid))
        // What the new one said is kept for the answer. Under load its last screen can be saved only after the answer went,
        // which then has no words, as a handoff's can.
        let hosted = store.hosted.runtime.appendingPathComponent("hosted")
        let new = try #require(try FileManager.default.contentsOfDirectory(atPath: hosted.path).first { $0.hasPrefix("sa-") && $0 != old })
        #expect(await eventually { await store.hosted.lastWords(new)?.contains("turbo is not an effort level") == true })
    } catch { Issue.record(error) }
    await fixture.cleanUp()
}
