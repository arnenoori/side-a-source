import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

private let hasTmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].contains { FileManager.default.isExecutableFile(atPath: $0) }

/// The app quit after it wrote down that it was starting `id` and before it wrote down that it started: the journal as
/// the disk then held it, and the app launched again on it.
@MainActor
private func quitWhileStarting(_ computer: Computer, _ id: String, logins: FakeLogins, away: String? = nil) throws {
    var entry = try #require(computer.moves.journal[id])
    entry.step = .starting
    try computer.moves.record { journal in
        journal.begin(entry)
        if let away, var left = journal[away] { left.step = .away; journal.begin(left) }
    }
    computer.moves = computer.makeMoves()
    computer.moves.logins = logins
}

/// Started before the app quit: after the relaunch it is live, and the computer it came from hears that the login that
/// came with it is stored here, so it deletes its own copy instead of putting it back.
@MainActor @Test(.enabled(if: hasTmux))
func aMoveTheAppWasStartingWhenItQuitStillSaysItsLoginIsHere() async throws {
    let (laptop, mini, peer) = try await pair()
    do {
        let (_, there) = accounts(laptop, mini)
        let session = try await laptop.startSession()
        let state = try await laptop.moves.send(session, to: peer)
        #expect(await eventually { mini.agentAlive })

        try quitWhileStarting(mini, state.id, logins: there)
        #expect(mini.moves.state(state.id).status == .starting)
        await mini.moves.resolveStarting()
        #expect(mini.moves.journal[state.id]?.step == .live)
        #expect(mini.moves.state(state.id).account == "you@example.com")
    } catch { Issue.record(error) }
    await laptop.cleanUp()
    await mini.cleanUp()
}

/// Not started before the app quit: after the relaunch nothing of it is left, the login that came with it included.
@MainActor @Test(.enabled(if: hasTmux))
func aMoveTheAppWasStartingWhenItQuitAndThatNeverRanLeavesNothingBehind() async throws {
    let (laptop, mini, peer) = try await pair()
    do {
        let (_, there) = accounts(laptop, mini)
        let session = try await laptop.startSession()
        let state = try await laptop.moves.send(session, to: peer)
        #expect(await eventually { mini.agentAlive })
        for running in mini.hosted.sessions { try await mini.hosted.end(running.name) }
        #expect(await eventually { !mini.agentAlive })

        try quitWhileStarting(mini, state.id, logins: there)
        await mini.moves.resolveStarting()
        #expect(mini.moves.journal[state.id]?.step == .discarded)
        #expect(there.events == ["receive you@example.com", "remove"] && there.stored.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: mini.landing.appendingPathComponent("app").path))
    } catch { Issue.record(error) }
    await laptop.cleanUp()
    await mini.cleanUp()
}

/// Coming back to the computer it once left, and started there just before the app quit: after the relaunch it is
/// here again, not still away on the computer it came back from.
@MainActor @Test(.enabled(if: hasTmux))
func aSessionThatCameBackAsTheAppQuitIsHereAfterTheRelaunch() async throws {
    let (laptop, mini, peer) = try await pair()
    do {
        let session = try await laptop.startSession()
        let went = try await laptop.moves.send(session, to: peer)
        #expect(await eventually { mini.agentAlive })
        let back = try await mini.moves.send(try #require(mini.live().first), to: LocalPeer(laptop))
        #expect(await eventually { laptop.agentAlive })

        try quitWhileStarting(laptop, back.id, logins: FakeLogins(), away: went.id)
        #expect(laptop.moves.journal[went.id]?.step == .away)
        await laptop.moves.resolveStarting()
        #expect(laptop.moves.journal[back.id]?.step == .live && laptop.moves.journal[went.id]?.step == .returned)
        #expect(laptop.moves.ownership(of: Computer.conversationID) == .here)
    } catch { Issue.record(error) }
    await laptop.cleanUp()
    await mini.cleanUp()
}

/// A session that arrived with a login and then moved on: its arrival's record here is gone, and the computer it first
/// came from, asking late, still hears that the login didn't come back to it.
@MainActor @Test(.enabled(if: hasTmux))
func anArrivalThatMovedOnStillSaysItsLoginLeftItsSender() async throws {
    let (laptop, mini, peer) = try await pair()
    do {
        _ = accounts(laptop, mini)
        let session = try await laptop.startSession()
        let state = try await laptop.moves.send(session, to: peer)
        #expect(await eventually { mini.agentAlive })
        _ = try await mini.moves.send(try #require(mini.live().first), to: LocalPeer(laptop))

        #expect(mini.moves.incoming[state.id] == nil)
        #expect(mini.moves.state(state.id).account == "you@example.com")
        #expect(try await mini.moves.commit(state.id).account == "you@example.com")
    } catch { Issue.record(error) }
    await laptop.cleanUp()
    await mini.cleanUp()
}
