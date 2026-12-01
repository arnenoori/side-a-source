import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// The standby computer, as far as forgetting goes: it notes what it is told to delete.
private final class Forgetting: MovePeer, StandbyPeer, @unchecked Sendable {
    let id = "mini", name = "Mac mini"
    private let lock = NSLock()
    private var forgotten_: [String] = []
    var forgotten: [String] { lock.withLock { forgotten_ } }

    struct Unused: Error {}
    func offer(_ offer: MoveOffer) async throws -> MoveAnswer { throw Unused() }
    func part(_ move: String, _ name: String, _ index: Int, _ data: Data) async throws { throw Unused() }
    func stage(_ move: String, _ stage: MoveStage) async throws -> MoveState { throw Unused() }
    func commit(_ move: String, _ commit: MoveCommit) async throws -> MoveState { throw Unused() }
    func abort(_ move: String) async throws -> MoveState { throw Unused() }
    func state(_ move: String) async throws -> MoveState { throw Unused() }
    func standby(_ offer: StandbyOffer) async throws -> MoveAnswer { throw Unused() }
    func standbyPart(_ id: String, _ name: String, _ index: Int, _ data: Data) async throws { throw Unused() }
    func keep(_ id: String, _ stage: MoveStage) async throws { throw Unused() }
    func forget(_ conversation: String) async throws { lock.withLock { forgotten_.append(conversation) } }
}

/// One pass whose session list couldn't be read deletes nothing on the standby; a list that reads without the session does.
@MainActor @Test func aSessionListThatCantBeReadKeepsEveryCheckpoint() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    var listing: [LiveSession]?
    let places = Moves.Places(claudeProjects: root.appendingPathComponent("projects"), codexStores: [], landing: root.appendingPathComponent("landing"))
    let moves = Moves(root: root, hosted: HostedSessions(root: root, bridge: { _ in Data() }), places: places, me: { MacInfo(id: "laptop", name: "MacBook") },
                      bridge: { _ in Data("{}".utf8) }, live: { listing })
    let standby = Forgetting()
    moves.peer = { _ in standby }
    moves.standbyPeer = { standby.id }
    moves.checkpointed = ["c-1": Moves.Checkpointed(fingerprint: "f", at: 1, peer: standby.id)]

    await moves.checkpointAll()
    #expect(moves.checkpointed["c-1"] != nil && standby.forgotten.isEmpty)
    listing = []
    await moves.checkpointAll()
    #expect(moves.checkpointed.isEmpty && standby.forgotten == ["c-1"])
}
