import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

extension MoveTests {
    @Test func aMoveWhoseRecordCantBeWrittenOnceTheSessionStoppedStartsItHereAgain() async throws {
        var source = try Machine("build-box")
        let target = try Machine("spare-box")
        try source.signIn("you@example.com"); try target.signIn("you@example.com")
        let folder = try await source.project()
        source.settings.projects = [folder.path]
        try await withComputers([source, target]) { computers in
            let (a, b) = (computers[0], computers[1])
            try await link(a, to: b)
            let row = try await a.host(folder, prompt: "stay with me")
            let conversation = try #require(row.id)
            // The first record the move writes after the session stopped is the one the disk refuses, as a full disk
            // would: a folder where the journal goes takes no file in its place, whoever writes it (the Linux check runs as
            // root, which file modes don't stop).
            let journal = a.machine.state.appendingPathComponent("moves.json"), broken = Flag()
            await a.moves.set(clock: { [pid = row.pid] in
                if !broken.on, !DaemonMoves.alive(pid) {
                    broken.on = true
                    try? FileManager.default.removeItem(at: journal)
                    // swiftlint:disable:next swallowed_try -- `broken` and the expectations below say whether it took.
                    try? FileManager.default.createDirectory(at: journal.appendingPathComponent("in-the-way"), withIntermediateDirectories: true)
                }
                return Date().timeIntervalSince1970
            })
            await #expect(throws: MoveFailure.self) { try await a.moves.move(conversation, to: "spare-box") }
            try? FileManager.default.removeItem(at: journal)
            #expect(broken.on)
            #expect(await eventually(20) { await a.running(conversation) != nil })
            #expect(await a.moves.ownership(of: conversation).mayRun)
            #expect(await b.running(conversation) == nil)
        }
    }
}
