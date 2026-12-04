import Foundation
@testable import SideA
import SideACore
import Testing

@MainActor
@Test(.enabled(if: ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].contains { FileManager.default.isExecutableFile(atPath: $0) }))
func aReplyOfPhotosAloneIsSentNotOnlyTypedIn() async throws {
    let fixture = try HostedFixture()
    let hosted = HostedSessions(root: fixture.root, environment: fixture.environment, bridge: fixture.bridge)
    await hosted.install()
    do {
        try #require(hosted.available)
        var attention: [HostedSessions.Attention.Kind] = []
        hosted.onAttention = { _, said in attention.append(said.kind) }
        let name = try await hosted.start(.init(agent: .claude, cwd: fixture.project.path, mode: .new(model: nil)))
        #expect(await eventually { Hosting.ready(.claude, screen: await hosted.capture(name)) })
        let photo = "/tmp/Side A/uploads/one.jpg"
        try await hosted.reply(name, text: "", images: [photo])
        #expect(await eventually(8) { fixture.lines() == ["\"'\(photo)' \""] }, "\(fixture.lines())")
        #expect(attention.isEmpty, "\(attention)")
    } catch { Issue.record(error) }
    await fixture.cleanUp()
}
