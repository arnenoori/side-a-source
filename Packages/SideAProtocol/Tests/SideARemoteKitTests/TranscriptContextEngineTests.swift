import Foundation
@testable import SideARemoteKit
import SideAProtocol
import SideAProtocolFixtures
import Testing

private let sid = "8c1d2f3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f"

@Test(arguments: [false, true])
func theOpeningPageAsksForContextOnlyOfAMacThatGivesIt(_ gives: Bool) async throws {
    let mac = FakeMac()
    var said = hello
    if gives { said.capabilities.insert(.transcriptContext) }
    mac.hello(.init(body: json(said)))
    let body = try Fixtures.data("TranscriptPage.context")
    mac.respond { request in request.url?.path.hasSuffix("/transcript") == true ? .init(body: body) : .init(status: 404) }
    let sync = try engine(mac)
    await sync.start()
    let socket = try await mac.socket(0)
    socket.push(nil, .welcome(Welcome(epoch: "e5b0c7d2a1f3", seq: 41, replay: false, snapshotOverREST: false, hello: said)))
    try await until("live") { await sync.state.connection.isLive }
    let feed = await sync.transcript(sid)
    try await feed.loadLatest()
    let opened = try #require(mac.calls.first { $0.url?.path.hasSuffix("/transcript") == true }?.url)
    let query = URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(query == (gives ? [URLQueryItem(name: "context", value: "2")] : []))
    #expect(await feed.window.messages.map(\.seq) == [120, 161, 162, 163, 301, 448])
    await sync.stop()
}
