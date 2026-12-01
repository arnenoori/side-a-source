import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

extension MoveTests {
    /// A move undone by a later settling pass (the start request never arrived, the other computer dropped it) starts the
    /// session here again on the account it ran on, as one undone at once does, not on this computer's own login. No
    /// login went with it, the other computer being signed in to the same account already.
    @Test func aMoveUndoneByALaterPassStartsTheSessionAsItRan() async throws {
        var source = try Machine("build-box")
        let target = try Machine("spare-box")
        try source.signIn("you@example.com"); try target.signIn("alex@example.com")
        let work = try source.book.add("Work")
        try source.signIn("alex@example.com", folder: URL(fileURLWithPath: work.configDir))
        let folder = try await source.project()
        source.settings.projects = [folder.path]
        try await withComputers([source, target]) { computers in
            let (a, b) = (computers[0], computers[1])
            try await link(a, to: b)
            let row = try await a.host(folder, prompt: "on the work account", account: work)
            let conversation = try #require(row.id)
            await a.moves.set(peers: { StallingPeer(inner: LinkedPeer($0)) })
            await #expect(throws: MoveFailure.unknown(peer: "spare-box")) { try await a.moves.move(conversation, to: "spare-box") }
            let id = try #require(await a.moves.journal.all.first { $0.session == conversation }?.id)
            let entry = await a.moves.journal[id]
            #expect(entry?.login == nil && entry?.restart?.pin == work.id)

            await a.moves.set(peers: { LinkedPeer($0) })
            await a.moves.settle()
            #expect(await a.moves.journal[id]?.step == .returned)
            var again: LiveRow?
            #expect(await eventually(30) { again = await a.running(conversation); return again != nil })
            #expect(await a.engine.tmux.account(of: try #require(again?.hosted)) == work.id)
        }
    }

    /// A session that arrived with a login and then went back: its arrival's record there is gone, and the computer it
    /// first came from, asking late, still hears that the login was stored there.
    @Test func anArrivalThatMovedOnStillSaysItsLoginLeftItsSender() async throws {
        var source = try Machine("build-box")
        let target = try Machine("spare-box")
        try target.signIn("you@example.com")
        let work = try source.book.add("Work")
        try source.signIn("alex@example.com", folder: URL(fileURLWithPath: work.configDir))
        let folder = try await source.project()
        source.settings.projects = [folder.path]
        try await withComputers([source, target]) { computers in
            let (a, b) = (computers[0], computers[1])
            try await link(a, to: b)
            let conversation = try #require(try await a.host(folder, prompt: "on the work account", account: work).id)
            let moved = try await a.moves.move(conversation, to: "spare-box")
            #expect(moved.account == "alex@example.com")
            let name = try #require(await b.running(conversation)?.hosted)
            _ = try await b.moves.move(name, to: "build-box")

            #expect(await b.moves.incoming[moved.id] == nil)
            #expect(await b.moves.state(moved.id).account == "alex@example.com")
            #expect(try await b.moves.commit(moved.id).account == "alex@example.com")
        }
    }
}
