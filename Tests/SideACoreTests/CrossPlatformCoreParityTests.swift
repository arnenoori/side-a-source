import Foundation
import SideACore
import SideAProtocol
import Testing

@Suite("Cross-platform MoveTransfer & EventSubscriptions")
struct CrossPlatformCoreParityTests {
    @Test func moveTransferValidatesIDsModesChunksAndHashes() throws {
        #expect(MoveTransfer.wellFormed(move: "mv-123456"))
        #expect(!MoveTransfer.wellFormed(move: "mv-../bad"))
        #expect(!MoveTransfer.wellFormed(move: "mv-ABCDEF"))
        #expect(MoveTransfer.wellFormed(conversation: "abc-123"))
        #expect(!MoveTransfer.wellFormed(conversation: "../escape"))

        #expect(MoveTransfer.arrival(.plan, agent: .claude) == "plan")
        #expect(MoveTransfer.arrival(.acceptEdits, agent: .claude) == "acceptEdits")
        #expect(MoveTransfer.arrival(.bypassPermissions, agent: .claude) == "default")
        #expect(MoveTransfer.arrival(.plan, agent: .codex) == "default")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sa-move-transfer-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var received: [String: Int] = [:]

        #expect(throws: MoveTransfer.PartError.invalidPart) {
            try MoveTransfer.writePart(Data("x".utf8), piece: 0, of: "../evil", into: dir, received: &received)
        }
        #expect(throws: MoveTransfer.PartError.invalidPart) {
            try MoveTransfer.writePart(Data("x".utf8), piece: -1, of: "manifest.json", into: dir, received: &received)
        }

        let part0 = Data("hello ".utf8)
        let part1 = Data("world".utf8)
        try MoveTransfer.writePart(part0, piece: 0, of: "manifest.json", into: dir, received: &received)
        // Retrying the last written piece is idempotent.
        try MoveTransfer.writePart(part0, piece: 0, of: "manifest.json", into: dir, received: &received)
        #expect(throws: MoveTransfer.PartError.outOfOrder) {
            try MoveTransfer.writePart(part1, piece: 2, of: "manifest.json", into: dir, received: &received)
        }
        try MoveTransfer.writePart(part1, piece: 1, of: "manifest.json", into: dir, received: &received)

        let url = dir.appendingPathComponent("manifest.json")
        #expect(try MoveTransfer.size(url) == 11)
        let hash = try MoveTransfer.sha256(url)
        let stage = MoveStage(parts: [MovePart(name: "manifest.json", sha256: hash, size: 11)])
        #expect(MoveTransfer.intact(stage, in: dir))
        let badStage = MoveStage(parts: [MovePart(name: "manifest.json", sha256: "deadbeef", size: 11)])
        #expect(!MoveTransfer.intact(badStage, in: dir))
    }

    @Test func eventSubscriptionsEnforceFIFOBoundAndCursorAdvancement() {
        var subs = EventSubscriptions()
        #expect(subs.isEmpty)
        for i in 1...10 {
            subs.subscribe([SessionKey("s\(i)"): Cursor("c\(i)")], limit: 8)
        }
        #expect(subs.cursors.count == 8)
        #expect(subs.cursor(for: SessionKey("s1")) == nil)
        #expect(subs.cursor(for: SessionKey("s2")) == nil)
        #expect(subs.cursor(for: SessionKey("s3")) == .some(Cursor("c3")))

        subs.advance(session: SessionKey("s3"), from: Cursor("c3"), to: Cursor("c99"))
        #expect(subs.cursor(for: SessionKey("s3")) == .some(Cursor("c99")))
        // Mismatched `from` cursor does not overwrite.
        subs.advance(session: SessionKey("s3"), from: Cursor("c3"), to: Cursor("c100"))
        #expect(subs.cursor(for: SessionKey("s3")) == .some(Cursor("c99")))

        subs.unsubscribe([SessionKey("s3")])
        #expect(subs.cursor(for: SessionKey("s3")) == nil)
        #expect(subs.cursors.count == 7)
    }
    @Test func aSessionAskedForAgainIsNotTheOneThatFallsOff() {
        var subs = EventSubscriptions()
        for i in 1...8 { subs.subscribe([SessionKey("s\(i)"): Cursor("c\(i)")]) }
        subs.subscribe([SessionKey("s1"): Cursor("c1"), SessionKey("s9"): Cursor("c9")])
        #expect(Set(subs.keys) == Set((3...9).map { SessionKey("s\($0)") } + [SessionKey("s1")]))
    }
}
