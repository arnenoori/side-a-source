import Foundation
@testable import SideARemoteKit
import SideAProtocol
import SideAProtocolFixtures
import Testing

/// A welcome carries no top-level `seq`, so one that doesn't decode can't be placed in the sequence: without it the
/// connection never goes live, and the stream is dropped and opened again.
@Test func aWelcomeThatDoesNotDecodeReconnects() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let first = try await mac.socket(0)
    first.push(raw: #"{"at":1,"type":"welcome","data":{"epoch":7}}"#)
    let second = try await mac.socket(1)
    #expect(first.closedByClient != nil)
    try second.push(fixture: "ServerEvent.welcome")
    try second.push(fixture: "ServerEvent.snapshot")
    try await until("live") { let state = await sync.state; return state.seq == 41 && state.connection.isLive }
    await sync.stop()
}

/// After a welcome that can't replay, events wait for the snapshot; one that doesn't decode would hold them for good.
@Test func aSnapshotThatDoesNotDecodeReconnects() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let first = try await mac.socket(0)
    try first.push(fixture: "ServerEvent.welcome")
    first.push(raw: #"{"at":1,"type":"snapshot","data":{"epoch":7}}"#)
    let second = try await mac.socket(1)
    #expect(first.closedByClient != nil)
    try second.push(fixture: "ServerEvent.welcome")
    try second.push(fixture: "ServerEvent.snapshot")
    try await until("snapshot") { await sync.state.seq == 41 }
    await sync.stop()
}

/// A Mac running an agent this build doesn't know: its rows come in as `unknown`, and the rest of the snapshot with them.
@Test func aSnapshotNamingAnUnknownAgentStillGoesLive() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let socket = try await mac.socket(0)
    try socket.push(fixture: "ServerEvent.welcome")
    var frame = try #require(JSONSerialization.jsonObject(with: Fixtures.data("future/ServerEvent.snapshot-unknown-agent")) as? [String: Any])
    frame["at"] = 1
    socket.push(raw: String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self))
    try await until("live") { let state = await sync.state; return state.seq == 41 && state.connection.isLive }
    let state = await sync.state
    #expect(state.sessions.values.map(\.agent).sorted { $0.rawValue < $1.rawValue } == [.claude, .unknown])
    #expect(state.accounts.values.map(\.provider) == [.unknown] && state.requests.values.map(\.agent) == [.unknown])
    #expect(mac.sockets.count == 1, "no reconnect")
    await sync.stop()
}
