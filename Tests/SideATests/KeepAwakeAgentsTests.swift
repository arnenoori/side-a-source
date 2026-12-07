import Foundation
@testable import SideA
import SideACore
import Testing

/// The bridge's live list, as the test sets it: nil until it has answered.
@MainActor
private final class LiveList {
    var status: String?
    var asked = 0
    func sessions(_ pid: Int) -> [LiveSession]? {
        asked += 1
        return status.map { [LiveSession(pid: pid, sessionID: "s1", name: nil, title: nil, cost: nil, cwd: "/Users/you/app", status: LiveStatus(rawValue: $0), waitingFor: nil, since: nil)] }
    }
}

@MainActor
@Test func aSessionClaudeCodeCallsBusyKeepsTheMacAwakeOnlyWhileTheBridgeAgrees() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("agents \(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let registry = home.appendingPathComponent(".claude/sessions")
    try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
    // A process that is alive, standing in for the session's.
    let pid = Int(getpid())
    try JSONSerialization.data(withJSONObject: ["pid": pid, "sessionId": "s1", "cwd": "/Users/you/app", "status": "busy"])
        .write(to: registry.appendingPathComponent("\(pid).json"))
    // A long build writes nothing to the transcript while it runs.
    let transcript = home.appendingPathComponent(".claude/projects/\(AgentActivity.projectFolder("/Users/you/app"))/s1.jsonl")
    try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: transcript)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 3_600)], ofItemAtPath: transcript.path)

    let live = LiveList()
    let agents = WorkingAgents(home: home, root: "/Users/you/Library/Application Support/SideA") { live.sessions(pid) }
    #expect(await agents.count() == 1)
    // Stopped with Control-Z, then a turn that ended though the registry still says busy, then a long build, then a
    // background job after the turn.
    for (status, working) in [("stopped", 0), ("idle", 0), ("busy", 1), ("shell", 1), ("waiting", 0)] {
        live.status = status
        #expect(await eventually(2) { await agents.count() == working }, "\(status)")
    }
}

@MainActor
@Test func theBridgesAnswerStandsByTheTimeTheCountIsFor() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("agents \(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let registry = home.appendingPathComponent(".claude/sessions")
    try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
    let pid = Int(getpid())
    try JSONSerialization.data(withJSONObject: ["pid": pid, "sessionId": "s1", "cwd": "/Users/you/app", "status": "busy"])
        .write(to: registry.appendingPathComponent("\(pid).json"))
    let live = LiveList()
    live.status = "idle"
    let started = Date()
    let agents = WorkingAgents(home: home, root: "/Users/you/Library/Application Support/SideA") { live.sessions(pid) }
    #expect(await eventually(10) { await agents.count() == 0 }, "the bridge says the turn ended")
    // The bridge stops answering: once its last answer is too old for the time counted, the registry decides again.
    live.status = nil
    #expect(await agents.count(now: started.addingTimeInterval(WorkingAgents.answerStands - 10)) == 0)
    #expect(await agents.count(now: Date().addingTimeInterval(WorkingAgents.answerStands + 10)) == 1)
}

@MainActor
@Test func withNoAnswerFromTheBridgeTheRegistryDecides() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("agents \(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let registry = home.appendingPathComponent(".claude/sessions")
    try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
    let pid = Int(getpid())
    try JSONSerialization.data(withJSONObject: ["pid": pid, "sessionId": "s1", "cwd": "/Users/you/app", "status": "busy"])
        .write(to: registry.appendingPathComponent("\(pid).json"))
    let live = LiveList()
    let agents = WorkingAgents(home: home, root: "/Users/you/Library/Application Support/SideA") { live.sessions(pid) }
    #expect(await agents.count() == 1)
    #expect(await eventually(2) { live.asked > 0 })
    #expect(await agents.count() == 1)
}
