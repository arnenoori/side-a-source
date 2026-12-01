import Foundation
@testable import SideARemoteKit
import SideAProtocol
import Testing

/// An event that doesn't decode is repaired by reading the state afresh. When that read fails too, the event must not
/// count as had: the next hello asks for it again.
@Test func aFailedRepairAsksForTheEventAgain() async throws {
    let mac = FakeMac()
    mac.respond { _ in .init(status: 503) }
    let sync = try engine(mac)
    await sync.start()
    let first = try await mac.socket(0)
    try first.push(fixture: "ServerEvent.welcome")
    try first.push(fixture: "ServerEvent.snapshot")
    try await until("snapshot") { await sync.state.seq == 41 }

    first.push(raw: #"{"seq":42,"at":1,"type":"request.add","data":{"unreadable":true}}"#)
    let second = try await mac.socket(1)
    guard case .hello(_, let lastSeq, _)? = second.sent.first else {
        Issue.record("no hello on the new socket")
        return await sync.stop()
    }
    #expect(lastSeq == 41)
    #expect(await sync.state.seq == 41)
    await sync.stop()
}
