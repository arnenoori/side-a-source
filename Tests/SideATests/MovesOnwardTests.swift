import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

private let hasTmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].contains { FileManager.default.isExecutableFile(atPath: $0) }

@MainActor @Test(.enabled(if: hasTmux))
func aSessionThatWentOnToAThirdComputerComesStraightBackFromThereUnlessItRunsHereAlready() async throws {
    let (laptop, mini, toMini) = try await pair()
    let studio = try Computer("Mac Studio")
    await studio.hosted.install()
    let conversation = Computer.conversationID
    do {
        _ = try await laptop.moves.send(try await laptop.startSession(), to: toMini)
        #expect(await eventually { mini.agentAlive && !mini.live().isEmpty })
        _ = try await mini.moves.send(try #require(mini.live().first), to: LocalPeer(studio))
        #expect(await eventually { studio.agentAlive && !studio.live().isEmpty })
        #expect(!mini.agentAlive)
        #expect(laptop.moves.ownership(of: conversation) == .away(peer: "Mac mini"))

        // Started on the laptop by hand meanwhile: taking it in would make two of it.
        let byHand = try await laptop.hosted.start(.init(agent: .claude, cwd: laptop.fixture.project.path, mode: .new(model: nil)))
        #expect(await eventually { laptop.agentAlive && !laptop.live().isEmpty })
        await #expect(throws: MoveFailure.self) { _ = try await studio.moves.send(try #require(studio.live().first), to: LocalPeer(laptop)) }
        #expect(await eventually { studio.agentAlive && !studio.live().isEmpty })
        try await laptop.hosted.end(byHand)
        #expect(await eventually { !laptop.agentAlive })

        // The laptop last saw it leave for the Mac mini; it runs on the Mac Studio now, which sends it straight back.
        let back = try await studio.moves.send(try #require(studio.live().first), to: LocalPeer(laptop))
        #expect(back.status == .live)
        #expect(await eventually { laptop.agentAlive })
        #expect(!studio.agentAlive && !mini.agentAlive)
        #expect(laptop.moves.ownership(of: conversation) == .here)
        #expect(laptop.moves.journal.all.filter { $0.role == .source }.map(\.step) == [.returned])
        #expect(studio.moves.ownership(of: conversation) == .away(peer: "MacBook"))
    } catch { Issue.record(error) }
    for computer in [laptop, mini, studio] { await computer.cleanUp() }
}
