import Foundation
@testable import SideA
import SideAProtocol
import Testing

private func row(_ status: SessionStatus, requested: Bool = false, changedTurn: Bool = false, failed: Bool = false) -> RemoteSession {
    RemoteSession(id: "s1", agent: .claude, title: "Session", project: "app", status: status,
                  flag: failed ? SessionFlag(kind: .stuck, text: "Stuck") : nil, openRequests: requested ? ["r1"] : [],
                  turnID: changedTurn ? "t2" : "t1")
}

@MainActor @Test func everySnoozeStateWakesForExactlyItsApplicableEvents() {
    let states: [SessionStatus] = [.working, .starting, .idle, .finished, .exited, .waiting]
    for before in states {
        for after in states {
            for mask in 0..<64 {
                let timed = mask & 1 != 0, expired = mask & 2 != 0, requested = mask & 4 != 0
                let failed = mask & 8 != 0, changed = mask & 16 != 0, message = mask & 32 != 0
                let entry = Snoozes.Entry(snooze: SessionSnooze(choice: timed ? .hour : .needsMe, until: timed ? 200 : nil, at: 100),
                                          turnID: "t1", status: before)
                let view = row(after, requested: requested, changedTurn: changed, failed: failed)
                let ended = [.working, .starting].contains(before) && [.idle, .finished, .exited].contains(after)
                let expected: Snoozes.Wake? = if requested || after == .waiting { .request }
                else if failed { .failure }
                else if timed && expired { .time }
                else if changed || message { .message }
                else if !timed && ended { .finished }
                else { nil }
                let wake = Snoozes.woken(entry, view, prompt: message ? 101 : 100, now: expired ? 200 : 199)
                #expect(wake == expected, "\(before) → \(after), flags \(mask)")
            }
        }
    }
}

@MainActor @Test func aRestartLoadsTheSnoozeAndAPermissionRequestErasesIt() {
    let file = TestRoots.make().appendingPathComponent("snoozes.json")
    let date = Date(timeIntervalSince1970: 100)
    let first = Snoozes(url: file).snooze(row(.working), .needsMe, until: nil, now: date)
    let restarted = Snoozes(url: file)
    #expect(first != nil && restarted.current(row(.working), prompt: 100, now: date) == first)
    #expect(restarted.current(row(.working, requested: true), now: date) == nil)
    #expect(restarted.snooze(row(.waiting), .needsMe, until: nil, now: date) == nil)
    #expect(Snoozes(url: file).entries.isEmpty)
}
