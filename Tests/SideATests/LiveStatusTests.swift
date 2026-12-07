import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

// What each question asked of a session's status answers, for every status the bridge's live list and Claude Code's
// registry use, a word neither uses yet and none at all. A status added later is one more row in each table.

private let statuses = ["busy", "waiting", "idle", "shell", "stopped", "unknown", "compacting", ""]

private func live(_ status: String, pid: Int = 990_001, agent: String = "claude", hosted: String? = nil, since: Double? = nil) throws -> LiveSession {
    var object: [String: Any] = ["pid": pid, "id": "s\(pid)", "status": status, "agent": agent, "cwd": "/Users/you/app", "kind": "interactive",
                                 "started": 1_700_000_000]
    object["hosted"] = hosted
    object["since"] = since
    return try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object))
}

private func answers<T>(_ table: [String: T], _ question: (String) throws -> T) rethrows -> [String: T] {
    #expect(Set(table.keys) == Set(statuses), "every status has an answer")
    return try Dictionary(uniqueKeysWithValues: statuses.map { ($0, try question($0)) })
}

@MainActor @Test func thePhoneReadsEachStatusAsItAlwaysHas() throws {
    let expected = ["busy": "working", "waiting": "waiting", "idle": "idle", "shell": "idle", "stopped": "unknown", "unknown": "unknown",
                    "compacting": "compacting", "": ""]
    #expect(try answers(expected) { WireBuilders.status(try live($0)).rawValue } == expected)
}

@MainActor @Test func aHostedSessionMovesByItsStatus() throws {
    let working = "It's working. Move it when it has finished its turn."
    let asking = "It's waiting for an answer. Answer it first, or move it after this turn."
    let unsure = "Side A can't tell yet whether it's working. Try again in a moment."
    let expected: [String: [String?]] = [
        "busy": [working, nil, nil], "waiting": [working, nil, asking], "idle": [nil, nil, nil], "shell": [working, nil, nil],
        "stopped": [working, unsure, unsure], "unknown": [working, unsure, unsure], "compacting": [working, unsure, unsure], "": [working, unsure, unsure],
    ]
    let got = try answers(expected) { status in
        let session = try live(status, hosted: "sa-app-1a2b")
        return [MoveRequest.When.idle, .afterTurn, .now].map { Moves.refusal(session, when: $0) }
    }
    #expect(got == expected)
}

@MainActor @Test func aTerminalSessionContinuesHereByItsStatus() throws {
    let working = "It's working. Continue it here once it's idle."
    let jobs = "Its background jobs are still running. Continue it here once they finish."
    let unsure = "Side A can't tell what that session is doing, so it was left running."
    let expected: [String: [String?]] = [
        "busy": [working, working], "waiting": [nil, working], "idle": [nil, nil], "shell": [jobs, jobs], "stopped": [unsure, unsure],
        "unknown": [unsure, unsure], "compacting": [unsure, unsure], "": [unsure, unsure],
    ]
    let got = try answers(expected) { status in
        try ["claude", "codex"].map { HostedSessions.continueRefusal(try live(status, agent: $0)) }
    }
    #expect(got == expected)
}

@MainActor @Test func quittingAsksFirstWhileATurnRunsItAsksOrABackgroundJobRuns() throws {
    let expected = ["busy": false, "waiting": false, "idle": true, "shell": false, "stopped": true, "unknown": true, "compacting": true, "": true]
    #expect(try answers(expected) { SessionStore.quitsQuietly(try live($0)) } == expected)
    let job = ["busy": false, "waiting": false, "idle": false, "shell": true, "stopped": false, "unknown": false, "compacting": false, "": false]
    #expect(try answers(job) { SessionStore.quitNote(try live($0)).hasPrefix("It's still running a background job.") } == job)
}

@MainActor @Test func quitIdleQuitsOnlyAnIdleSession() throws {
    let expected = ["busy": false, "waiting": false, "idle": true, "shell": false, "stopped": false, "unknown": false, "compacting": false, "": false]
    #expect(try answers(expected) { SessionCommands.quitsAsIdle(try live($0, since: 0), since: 60) } == expected)
}

@MainActor @Test func onlyAnIdleSessionGoesStale() throws {
    let expected = ["busy": false, "waiting": false, "idle": true, "shell": false, "stopped": false, "unknown": false, "compacting": false, "": false]
    #expect(try answers(expected) { try live($0, since: 0).stale } == expected)
}

@MainActor @Test func theSessionsWindowSortsEachStatusIntoItsSection() throws {
    let store = AccountStore.forTest()
    store.sessions.live = try statuses.enumerated().map { try live($1, pid: 990_100 + $0) }
    func named(_ rows: [LiveSession]) -> Set<String> { Set(rows.map { statuses.indices.contains($0.pid - 990_100) ? statuses[$0.pid - 990_100] : "?" }) }
    #expect(named(store.sessions.waiting) == ["waiting"])
    #expect(named(store.sessions.running) == ["busy", "idle", "shell", "stopped", "unknown", "compacting", ""])
    #expect(named(store.sessions.listed.working) == ["busy"])
    #expect(named(store.sessions.listed.idle) == ["idle", "shell", "stopped", "unknown", "compacting", ""])
    #expect(named(Array(store.sessions.liveByID.values)) == ["busy", "waiting", "shell", "stopped", "unknown", "compacting", ""])
    // A finished turn shows as finished unless the session has since asked or started another.
    store.island.ready = store.sessions.live.map {
        Island.Ready(finish: IslandFinish(agent: .claude, sessionID: $0.sessionID, cwd: $0.cwd, pid: nil, summary: "Done."), title: "Done")
    }
    let ids = Dictionary(uniqueKeysWithValues: store.sessions.live.compactMap { row in row.sessionID.map { ($0, row) } })
    #expect(named(store.sessions.finished.compactMap { $0.finish.sessionID.flatMap { ids[$0] } }) == ["idle", "shell", "stopped", "unknown", "compacting", ""])
}

@Test func keepAwakeCountsWhatClaudeCodesRegistryCallsAtWork() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("statuses \(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let registry = home.appendingPathComponent(".claude/sessions"), projects = home.appendingPathComponent(".claude/projects")
    try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
    let pids = Dictionary(uniqueKeysWithValues: statuses.enumerated().map { ($1, 2_000 + $0) })
    for (status, pid) in pids {
        try JSONSerialization.data(withJSONObject: ["pid": pid, "sessionId": "s\(pid)", "cwd": "/Users/you/app", "status": status])
            .write(to: registry.appendingPathComponent("\(pid).json"))
    }
    func counted() -> Set<String> {
        let found = Set(AgentActivity.claudeAtWork(registry: registry, projects: projects, excluding: nil, now: Date(), alive: { _ in true }))
        return Set(pids.filter { found.contains($0.value) }.keys)
    }
    #expect(counted() == ["busy", "shell"])
    // A turn's transcript untouched for hours ends what "busy" claims; a background job writes none, so "shell" stays.
    for pid in pids.values {
        let transcript = projects.appendingPathComponent(AgentActivity.projectFolder("/Users/you/app")).appendingPathComponent("s\(pid).jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: transcript)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-4 * 3_600)], ofItemAtPath: transcript.path)
    }
    #expect(counted() == ["shell"])
}

/// What the bridge's live list last said of the session.
@MainActor
private final class Said {
    var status = "busy"
}

@MainActor @Test func keepAwakeCountsABusySessionWhileTheBridgeCallsItAtWork() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("statuses \(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let registry = home.appendingPathComponent(".claude/sessions")
    try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
    let pid = Int(getpid())
    try JSONSerialization.data(withJSONObject: ["pid": pid, "sessionId": "s1", "cwd": "/Users/you/app", "status": "busy"])
        .write(to: registry.appendingPathComponent("\(pid).json"))
    let rows = Dictionary(uniqueKeysWithValues: try statuses.map { ($0, try live($0, pid: pid)) })
    let said = Said()
    let agents = WorkingAgents(home: home, root: "/Users/you/Library/Application Support/SideA") { rows[said.status].map { [$0] } }
    let expected = ["busy": 1, "waiting": 0, "idle": 0, "shell": 1, "stopped": 0, "unknown": 0, "compacting": 0, "": 0]
    #expect(Set(expected.keys) == Set(statuses))
    for status in statuses {
        let want = try #require(expected[status])
        // From the opposite count first, so reaching this one takes an answer about this status.
        said.status = want == 1 ? "idle" : "busy"
        #expect(await eventually(2) { await agents.count() == 1 - want }, "before \(status)")
        said.status = status
        #expect(await eventually(2) { await agents.count() == want }, "\(status)")
    }
}

@Test func aPromptStaysOpenOnlyWhileItsSessionIsWaiting() {
    let arrived = Date(timeIntervalSince1970: 1000)
    let request = IslandRequest(agent: .claude, sessionID: "s1", cwd: "/r", tool: "AskUserQuestion", action: .question([]), pid: 42)
    let expected: [String: IslandSession.Verdict] = ["busy": .answered, "waiting": .open, "idle": .answered, "shell": .answered,
                                                     "stopped": .answered, "unknown": .answered, "compacting": .answered, "": .answered]
    let got = answers(expected) { status in
        IslandSession.verdict(request, arrived: arrived, in: [island(status, since: 1004)], alive: { _ in true }, now: Date(timeIntervalSince1970: 1010))
    }
    #expect(got == expected)
}

private func island(_ status: String, since: Double) -> IslandSession {
    IslandSession(pid: 42, sessionID: "s1", status: LiveStatus(rawValue: status), since: Date(timeIntervalSince1970: since))
}
