@testable import SideARemoteKit
import SideAProtocol
import Testing

/// A session whose key changes (`/clear`, a resume, a Codex thread starting) is removed under the old key with the new one
/// named (`replacedBy`): the state keeps that, so a page open on the old key can follow the session.
@Test func aRemovalThatNamesTheNewKeyIsKept() {
    var value = Reconciler()
    let session = RemoteSession(id: "pid-41-100", agent: .codex, title: "Fix the build", project: "app", status: .working)
    _ = value.apply(.sessionUpsert(session))
    _ = value.apply(.sessionRemove(id: "pid-41-100", replacedBy: "thread-1"))
    #expect(value.state.sessions["pid-41-100"] == nil)
    #expect(value.state.replaced == ["pid-41-100": "thread-1"])
    _ = value.apply(.sessionRemove(id: "gone", replacedBy: nil))
    #expect(value.state.replaced == ["pid-41-100": "thread-1"], "an ended session names nothing")
}

@Test func aKeyThatChangesAgainCarriesTheEarlierKeysToTheLatest() {
    var value = Reconciler()
    _ = value.apply(.sessionRemove(id: "a", replacedBy: "b"))
    _ = value.apply(.sessionRemove(id: "b", replacedBy: "c"))
    #expect(value.state.replaced == ["a": "c", "b": "c"])
    _ = value.apply(.sessionRemove(id: "c", replacedBy: "a"))
    #expect(value.state.replaced["a"] == nil, "a key that comes back is the session's own again")
    #expect(value.state.replaced["b"] == "a" && value.state.replaced["c"] == "a")
}

@Test func onlyTheLatestFiftyAreKept() {
    var value = Reconciler()
    for index in 0..<60 { _ = value.apply(.sessionRemove(id: "old-\(index)", replacedBy: "new-\(index)")) }
    #expect(value.state.replaced.count == 50)
    #expect(value.state.replaced["old-59"] == "new-59" && value.state.replaced["old-0"] == nil)
}
