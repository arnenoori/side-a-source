import Foundation
@testable import SideARemoteKit
import SideAProtocol
import SideAProtocolFixtures
import Testing

/// A change this phone made and the Mac confirmed holds in the state from the Mac's answer on, instead of flipping back
/// until the Mac's own event about it arrives a second later; and a hosted session's notice lasts only while its session
/// is as it was.

private func account(_ id: String, active: Bool) -> RemoteAccount {
    RemoteAccount(id: id, name: id.capitalized, provider: .claude, ready: true, active: active)
}

private func hosted(_ name: String, alive: Bool = true) -> HostedSession {
    HostedSession(name: name, agent: .claude, cwd: "/Users/you/app", project: "app", createdAt: 1, alive: alive)
}

@Test func theMacsAnswerToThisPhonesSwitchIsTakenAtTheSeqHeld() {
    var value = Reconciler()
    value.apply(StateSnapshot(seq: 41, epoch: "e1", accounts: [account("work", active: true), account("home", active: false)]))
    let switched = AccountList(accounts: [account("work", active: false), account("home", active: true)], seq: 41)
    let refreshed = value.replace(switched, asked: "e1")
    #expect(!refreshed, "a refresh at the seq held tells nothing new")
    let answered = value.replace(switched, asked: "e1", own: true)
    #expect(answered, "the Mac made this phone's change before its event has a seq")
    #expect(value.state.accounts["home"]?.active == true)
    let older = value.replace(AccountList(accounts: [], seq: 40), asked: "e1", own: true)
    #expect(!older, "an older answer still loses")
    let elsewhere = value.replace(switched, asked: "e0", own: true)
    #expect(!elsewhere, "nor one asked in another epoch")
}

@Test func aSnapshotKeepsANoticeOnlyWhileItsSessionIsAsItWas() {
    var value = Reconciler()
    value.apply(StateSnapshot(seq: 1, epoch: "e1", hosted: [hosted("sa-app-1"), hosted("sa-app-2"), hosted("sa-app-3")]))
    for name in ["sa-app-1", "sa-app-2", "sa-app-3"] {
        _ = value.apply(.hostedAttention(HostedAttention(name: name, kind: .trust, text: "Trust?")))
    }
    value.apply(StateSnapshot(seq: 9, epoch: "e1", hosted: [hosted("sa-app-1"), hosted("sa-app-2", alive: false)]))
    #expect(Set(value.state.attention.keys) == ["sa-app-1"], "changed or gone while away, the notice is over")
}

@Test func aNoticeDealtWithAndAnAutopilotAnswerHoldInTheEnginesState() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let socket = try await mac.socket(0)
    try socket.push(fixture: "ServerEvent.welcome")
    try socket.push(fixture: "ServerEvent.snapshot")
    try await until("snapshot") { await sync.state.seq == 41 }
    socket.push(42, .hostedAttention(HostedAttention(name: "sa-app-3f9c", kind: .trust, text: "Trust?")))
    try await until("the notice") { await sync.state.attention["sa-app-3f9c"] != nil }
    var states = sync.updates.makeAsyncIterator()
    await sync.dismissAttention("sa-app-3f9c")
    #expect(await sync.state.attention["sa-app-3f9c"] == nil)
    await sync.adoptAutopilot(AutopilotState(enabled: true))
    #expect(await sync.state.autopilot?.enabled == true)
    var published = await states.next()
    while let state = published, state.autopilot?.enabled != true { published = await states.next() }
    #expect(published?.attention["sa-app-3f9c"] == nil, "what is published says so too")
    await sync.stop()
}
