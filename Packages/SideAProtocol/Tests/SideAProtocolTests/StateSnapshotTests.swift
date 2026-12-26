import Foundation
import SideAProtocol
import SideAProtocolFixtures
import Testing

/// What opened and closed since a snapshot, in it: a request asked again is there once, and one that went is gone.
@Test func aSnapshotTakesWhatOpenedAndClosedSince() throws {
    let bash = RemoteRequest(id: "bash", agent: .claude, tool: "Bash", action: .command("ls"), risk: .normal, answers: [.allow], title: "ls", arrivedAt: 1)
    let plan = RemoteRequest(id: "plan", agent: .claude, tool: "ExitPlanMode", action: .plan("1."), risk: .low, answers: [.approvePlan], title: "Plan", arrivedAt: 2)
    let turn = try JSONDecoder().decode(FinishedSession.self, from: Fixtures.data("FinishedSession.follow-up"))
    let resolved = RequestResolution(requestID: bash.id, by: .mac, answer: .allow, at: 1)
    let saved = StateSnapshot(seq: 4, epoch: "e", requests: [bash])
    let since: [ServerEvent] = [.requestAdd(plan), .requestAdd(plan), .finishedAdd(turn), .requestResolve(resolved)]
    #expect(saved.opening(since) == StateSnapshot(seq: 4, epoch: "e", finished: [turn], requests: [plan]))
    #expect(saved.opening(since + [.finishedResolve(sessionID: turn.sessionID, reason: "opened")]).finished.isEmpty)
}
