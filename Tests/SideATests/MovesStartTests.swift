import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

private let hasTmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].contains { FileManager.default.isExecutableFile(atPath: $0) }

/// The computer it went to answers "live" only once the agent has got past its start: one that exits at once never
/// ran, and the session starts again where it came from.
@MainActor @Test(.enabled(if: hasTmux))
func anArrivalWhoseAgentStopsAsItStartsIsRefusedAndTheSessionStaysHere() async throws {
    let (laptop, mini, peer) = try await pair()
    do {
        let session = try await laptop.startSession()
        let first = session.pid
        let quits = mini.fixture.base.appendingPathComponent("bin/claude")
        try "#!/bin/sh\necho 'No conversation found with that session ID'\nexit 1\n".write(to: quits, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: quits.path)
        await #expect(throws: MoveFailure.self) { _ = try await laptop.moves.send(session, to: peer) }
        #expect(await eventually { laptop.agentAlive && laptop.live().first?.pid != first })
        #expect(laptop.moves.ownership(of: Computer.conversationID) == .here)
        #expect(laptop.transcripts().count == 1)
        #expect(mini.transcripts().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: mini.landing.appendingPathComponent("app").path))
    } catch { Issue.record(error) }
    await laptop.cleanUp()
    await mini.cleanUp()
}

/// After a relaunch, a move this computer was starting is decided only once its sessions can be listed: hosting not up
/// yet, or the bridge not answering, is not "it never started".
@MainActor @Test func aMoveThisComputerWasStartingIsLeftAloneWhileItsSessionsCantBeListed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    let hosted = HostedSessions(root: root, bridge: { _ in Data() })
    var asked: [String] = []
    var listing: [LiveSession]?
    let places = Moves.Places(claudeProjects: root.appendingPathComponent("projects"), codexStores: [], landing: root.appendingPathComponent("landing"))
    let moves = Moves(root: root, hosted: hosted, places: places, me: { MacInfo(id: "mini", name: "Mac mini") }, bridge: { request in
        let object = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        asked.append(object?["action"] as? String ?? "")
        return Data("{}".utf8)
    }, live: { listing })
    let id = "mv-000000000009"
    let offer = MoveOffer(id: id, conversationID: Computer.conversationID, agent: .claude, project: "app", commits: [], from: MacInfo(id: "laptop", name: "MacBook"))
    try moves.record { $0.begin(MoveJournal.Entry(id: id, role: .destination, session: Computer.conversationID, agent: "claude", peer: "laptop",
                                                  peerName: "MacBook", step: .starting, at: 1)) }
    moves.incoming[id] = Moves.Incoming(offer: offer, repository: root.appendingPathComponent("app").path, mode: "default", name: "sa-app-1",
                                        folder: root.appendingPathComponent("app/.sidea-worktrees/sa-app-1").path)

    #expect(!hosted.available)
    await moves.resolveStarting()
    listing = []
    await moves.resolveStarting()
    #expect(moves.journal[id]?.step == .starting && moves.incoming[id] != nil && asked.isEmpty)
}

/// Hosting that stays off never says whether a move this computer was starting runs. After ten minutes of this run the
/// sender gets its session back, and what came stays: no checkout, conversation or login is taken away from under an
/// agent this computer can't see.
@MainActor @Test func aMoveThisComputerWasStartingGoesBackAfterTenMinutesOfHostingOffAndWhatCameStays() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    let hosted = HostedSessions(root: root, bridge: { _ in Data() })
    var asked: [String] = []
    let places = Moves.Places(claudeProjects: root.appendingPathComponent("projects"), codexStores: [], landing: root.appendingPathComponent("landing"))
    let moves = Moves(root: root, hosted: hosted, places: places, me: { MacInfo(id: "mini", name: "Mac mini") }, bridge: { request in
        let object = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        asked.append(object?["action"] as? String ?? "")
        return Data("{}".utf8)
    }, live: { [] })
    let logins = FakeLogins()
    moves.logins = logins
    var clock = 1_000.0
    moves.now = { clock }
    let id = "mv-00000000000a"
    let offer = MoveOffer(id: id, conversationID: Computer.conversationID, agent: .claude, project: "app", commits: [], from: MacInfo(id: "laptop", name: "MacBook"))
    try moves.record { $0.begin(MoveJournal.Entry(id: id, role: .destination, session: Computer.conversationID, agent: "claude", peer: "laptop",
                                                  peerName: "MacBook", step: .starting, at: 1)) }
    var known = Moves.Incoming(offer: offer, repository: root.appendingPathComponent("app").path, mode: "default", name: "sa-app-1",
                               folder: root.appendingPathComponent("app/.sidea-worktrees/sa-app-1").path)
    known.stored = "new"
    moves.incoming[id] = known

    #expect(!hosted.available)
    await moves.resolveStarting()
    clock += Moves.undecidedFor - 1
    await moves.resolveStarting()
    #expect(moves.journal[id]?.step == .starting)
    clock += 1
    await moves.resolveStarting()
    #expect(moves.journal[id]?.step == .discarded && moves.journal.status(id) == .discarded)
    #expect(asked.isEmpty && logins.events.isEmpty && moves.incoming[id] != nil)
}

/// The first record the move writes after the session stopped is the one the disk refuses: the session runs here again
/// instead of staying stopped.
@MainActor @Test(.enabled(if: hasTmux))
func aMoveWhoseRecordCantBeWrittenOnceTheSessionStoppedStartsItHereAgain() async throws {
    let (laptop, mini, peer) = try await pair()
    do {
        let session = try await laptop.startSession()
        // A folder where the journal goes takes no file in its place, as a full disk would refuse it.
        let journal = laptop.moves.folder.appendingPathComponent("journal.json")
        var broken = false
        laptop.moves.now = { [pid = session.pid] in
            if !broken, !ProcessCheck.alive(pid) {
                broken = true
                try? FileManager.default.removeItem(at: journal)
                // swiftlint:disable:next swallowed_try -- `broken` and the expectations below say whether it took.
                try? FileManager.default.createDirectory(at: journal.appendingPathComponent("in-the-way"), withIntermediateDirectories: true)
            }
            return Date().timeIntervalSince1970
        }
        await #expect(throws: MoveFailure.self) { _ = try await laptop.moves.send(session, to: peer) }
        try? FileManager.default.removeItem(at: journal)
        #expect(broken)
        #expect(await eventually { laptop.agentAlive && laptop.live().first?.pid != session.pid })
        #expect(!mini.agentAlive)
    } catch { Issue.record(error) }
    await laptop.cleanUp()
    await mini.cleanUp()
}
