import Foundation
import SideAProtocol
import Testing
@testable import SideACore

/// The app and the `sidea` CLI hold these stores at once, so one has to notice what the other wrote.
@Suite struct WorkspaceStoreTests {
    private func withFile(_ body: (URL) throws -> Void) throws {
        let root = try PrivateFiles.makeScratchDirectory(prefix: "sidea-workspace-store-")
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appendingPathComponent("store.json"))
    }

    @Test func quickCommandsNoticeAnotherStoresWritesAndARemovedFile() throws {
        try withFile { url in
            let app = QuickCommandsStore(url: url), other = QuickCommandsStore(url: url)
            let command = QuickCommand(id: "notes", label: "Review notes", text: "Review the notes")
            #expect(app.list().isEmpty)
            try other.replace([command])
            #expect(app.list() == [command])
            try FileManager.default.removeItem(at: url)
            #expect(app.list().isEmpty)
        }
    }

    @Test func sessionMetaNoticesAnotherStoresWritesAndKeepsWhatItHasWhenTheFileGoes() throws {
        try withFile { url in
            let app = SessionMetaStore(url: url), other = SessionMetaStore(url: url)
            #expect(app.entry(for: "child") == nil)
            other.setCheckpoint("Tests pass", for: "child", now: 1_000)
            #expect(app.entry(for: "child")?.checkpoint == "Tests pass")
            app.setMuted(true, for: "child", now: 1_001)
            #expect(other.entry(for: "child") == .init(checkpoint: "Tests pass", muted: true, updatedAt: 1_001))
            try FileManager.default.removeItem(at: url)
            #expect(app.entry(for: "child")?.muted == true)
        }
    }
}
