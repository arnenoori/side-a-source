import Foundation
@testable import SideA
import SideACore
import Testing
import SideAProtocol

private func row(_ status: SessionStatus = .working, requests: [RequestID] = [], turn: String? = "t1", flag: SessionFlag? = nil,
                 failure: SessionFailure? = nil) -> RemoteSession {
    var row = RemoteSession(id: "s1", agent: .claude, title: "Fix", project: "app", status: status, flag: flag, openRequests: requests, turnID: turn)
    row.failure = failure
    return row
}

@MainActor private func snoozes() -> Snoozes {
    Snoozes(url: FileManager.default.temporaryDirectory.appendingPathComponent("snoozes-\(UUID().uuidString).json"))
}

@MainActor
@Test func aSnoozeHidesNothingThatNeedsThePerson() {
    let store = snoozes()
    #expect(store.snooze(row(.waiting, requests: ["r1"]), .hour, until: Date().timeIntervalSince1970 + 3600) == nil)
    #expect(store.entries.isEmpty)

    let now = Date()
    let snoozed = row()
    #expect(store.snooze(snoozed, .threeHours, until: now.timeIntervalSince1970 + 3 * 3600, now: now) != nil)
    #expect(store.current(snoozed, now: now)?.choice == .threeHours)
    #expect(store.current(row(.idle), now: now) != nil && store.quiets("s1"))
    #expect(store.current(row(.waiting, requests: ["r1"]), now: now) == nil, "an open request wakes it")
    #expect(store.entries.isEmpty)
}

@MainActor
@Test(arguments: ["failure", "stuck", "time", "message"])
func eachEarlyWakeBringsItBack(_ cause: String) {
    let store = snoozes(), now = Date()
    store.snooze(row(), .morning, until: now.timeIntervalSince1970 + 3600, now: now)
    let woken: RemoteSession
    var at = now
    switch cause {
    case "failure": woken = row(failure: SessionFailure(kind: .contextFull, message: "Too long", retryable: false))
    case "stuck": woken = row(flag: SessionFlag(kind: .stuck, text: "No progress for 20 min"))
    case "time": woken = row(); at = now.addingTimeInterval(3601)
    default: woken = row(.working, turn: "t2")
    }
    #expect(store.current(woken, now: at) == nil)
    #expect(store.current(row(), now: at) == nil, "it stays awake")
}

@MainActor
@Test func untilItNeedsMeWakesWhenItFinishes() {
    let store = snoozes()
    store.snooze(row(), .needsMe, until: 123)
    #expect(store.current(row())?.until == nil && !store.quiets("s1"))
    #expect(store.current(row(.idle)) == nil)

    store.snooze(row(.idle), .needsMe, until: nil)
    #expect(store.current(row(.idle)) != nil)
    store.wake("s1")
    #expect(store.current(row(.idle)) == nil)
}

@MainActor
@Test func snoozesOutliveARestart() {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("snoozes-\(UUID().uuidString).json")
    Snoozes(url: url).snooze(row(), .hour, until: Date().timeIntervalSince1970 + 3600)
    #expect(Snoozes(url: url).current(row())?.choice == .hour)
    try? FileManager.default.removeItem(at: url)
}

private func codex(prompt: Double?) throws -> LiveSession {
    var object: [String: Any] = ["pid": Int(getpid()), "id": "thread-1", "status": "idle", "cwd": "/tmp/app", "started": 1_700_000_000, "agent": "codex"]
    object["promptAt"] = prompt
    return try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object))
}

@MainActor
@Test func aMessageTypedAtACodexTerminalWakesItsSnoozeOnce() throws {
    let store = AccountStore.forTest()
    let before = Date().timeIntervalSince1970 - 600
    var live = try codex(prompt: before)
    store.sessions.live = [live]
    let row = WireBuilders.session(live, store: store, finished: [])
    #expect(row.turnID == nil, "outside the shared server it names no turn")
    store.remote.snoozes.snooze(row, .threeHours, until: Date().timeIntervalSince1970 + 3 * 3600)
    #expect(WireBuilders.session(live, store: store, finished: []).snooze != nil)
    live = try codex(prompt: before)
    #expect(WireBuilders.session(live, store: store, finished: []).snooze != nil)

    live = try codex(prompt: Date().timeIntervalSince1970 + 1)
    store.sessions.live = [live]
    #expect(WireBuilders.session(live, store: store, finished: []).snooze == nil, "a new typed message wakes it")
    #expect(store.remote.snoozes.entries.isEmpty)
    #expect(WireBuilders.session(live, store: store, finished: []).snooze == nil, "once, and it stays awake")
}

@MainActor
@Test func aRestartDoesNotWakeASnoozeForAnOldCodexMessage() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("snoozes-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let now = Date()
    let row = RemoteSession(id: "s1", agent: .codex, title: "Fix", project: "app", status: .idle)
    Snoozes(url: url).snooze(row, .hour, until: now.timeIntervalSince1970 + 3600, now: now)
    let restarted = Snoozes(url: url)
    #expect(restarted.current(row, prompt: now.timeIntervalSince1970 - 5, now: now) != nil)
    #expect(restarted.current(row, prompt: nil, now: now) != nil)
    #expect(restarted.current(row, prompt: now.timeIntervalSince1970 + 5, now: now) == nil)
}
