import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

extension MoveTests {
    @Test func aSessionThatWentOnToAThirdComputerComesStraightBackFromThere() async throws {
        var source = try Machine("build-box")
        let middle = try Machine("spare-box"), last = try Machine("lab-box")
        for machine in [source, middle, last] { try machine.signIn("you@example.com") }
        let folder = try await source.project()
        source.settings.projects = [folder.path]
        try await withComputers([source, middle, last]) { computers in
            let (a, b, c) = (computers[0], computers[1], computers[2])
            try await link(a, to: b)
            try await link(b, to: c)
            try await link(c, to: a)
            let conversation = try #require(try await a.host(folder, prompt: "go round").id)
            let there = try await a.moves.move(conversation, to: "spare-box")
            let further = try await b.moves.move(try #require(there.session), to: "lab-box")
            #expect(further.status == .live)
            #expect(await c.running(conversation) != nil)
            #expect(await b.running(conversation) == nil)
            // The build box last saw it leave for the spare box; it runs on the lab box now, which sends it straight back.
            #expect(await a.moves.elsewhere(conversation)?.id == b.machine.hostID)
            let back = try await c.moves.move(try #require(further.session), to: "build-box")
            #expect(back.status == .live)
            #expect(await a.running(conversation) != nil)
            #expect(await c.running(conversation) == nil)
            #expect(await b.running(conversation) == nil)
            #expect(await a.moves.ownership(of: conversation).mayRun)
            #expect(await a.moves.journal.all.filter { $0.session == conversation && $0.role == .source }.map(\.step) == [.returned])
            #expect(await c.moves.elsewhere(conversation)?.id == a.machine.hostID)
        }
    }
}
