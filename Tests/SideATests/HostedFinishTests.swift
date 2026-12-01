import Foundation
@testable import SideA
import SideACore
import Testing

/// Exits at once with a line of its own, as a CLI that rejects its options does.
private let refusingAgent = """
#!/bin/sh
echo "error: turbo is not an effort level"
exit 1
"""

/// Two refreshes can both list a pane dead (the watcher's and a start's, say), and one finishes it while the other
/// waits. The other then reaches the same session, gone by now: its capture used to replace the kept last screen with
/// nothing, and the end was reported a second time, as `ended` even when the phone's End had killed it.
@MainActor
@Test(.enabled(if: ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].contains { FileManager.default.isExecutableFile(atPath: $0) }))
func aSessionListedDeadAgainAfterItWasFinishedKeepsItsLastScreenAndEndsOnce() async throws {
    let fixture = try HostedFixture()
    try refusingAgent.write(to: fixture.base.appendingPathComponent("bin/claude"), atomically: true, encoding: .utf8)
    let hosted = HostedSessions(root: fixture.root, environment: fixture.environment, bridge: fixture.bridge)
    var ended: [String] = []
    hosted.onEnded = { name, _, _ in ended.append(name) }
    await hosted.install()
    do {
        try #require(hosted.available)
        let name = try await hosted.start(.init(agent: .claude, cwd: fixture.project.path, mode: .new(model: nil)))
        let said = "turbo is not an effort level"
        #expect(await eventually { await hosted.refresh(); return await hosted.lastWords(name)?.contains(said) == true })
        #expect(ended == [name])

        // What the waiting refresh listed before the other finished it.
        let listed = HostedSessions.Session(name: name, agent: .claude, cwd: fixture.project.path, worktree: "", sessionID: "", origin: "", created: 0)
        await hosted.finish(listed, ended: "status 1")
        #expect(await hosted.lastWords(name)?.contains(said) == true)
        #expect(ended == [name])
    } catch { Issue.record(error) }
    await fixture.cleanUp()
}
