import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

// What a phone is told of each status the bridge's live list uses, a word it doesn't use yet and none at all, and what a
// hosted session may then do: the Mac's answers (Tests/SideATests/LiveStatusTests.swift), so a phone reads a Linux
// computer as it reads a Mac.

private let statuses = ["busy", "waiting", "idle", "shell", "stopped", "unknown", "compacting", ""]

private func hosted(_ status: String) throws -> LiveRow {
    try liveRow(["pid": 990_001, "id": "s1", "agent": "claude", "status": status, "cwd": "/home/you/app", "hosted": "sa-app-1a2b", "kind": "interactive"])
}

@Test func thePhoneReadsEachStatusAsTheMacTellsIt() throws {
    let expected = ["busy": "working", "waiting": "waiting", "idle": "idle", "shell": "idle", "stopped": "unknown", "unknown": "unknown",
                    "compacting": "compacting", "": ""]
    #expect(Set(expected.keys) == Set(statuses))
    for status in statuses {
        #expect(LiveBuilder.session(try hosted(status)).status.rawValue == expected[status], "\(status)")
    }
}

@Test func aHostedSessionTakesWhatItsStatusAllows() throws {
    let typed: Set<SessionAbility> = [.transcript, .end, .type]
    let expected: [String: Set<SessionAbility>] = [
        "busy": typed.union([.interrupt]), "waiting": typed, "idle": typed, "shell": typed,
        "stopped": [.transcript, .end], "unknown": [.transcript, .end], "compacting": [.transcript, .end], "": [.transcript, .end],
    ]
    #expect(Set(expected.keys) == Set(statuses))
    for status in statuses {
        #expect(LiveBuilder.session(try hosted(status)).abilities == expected[status], "\(status)")
    }
}

/// Moving quits it here, so only an idle session moves: not one whose turn left a background job running.
@Test func onlyAnIdleHostedSessionIsOfferedAMove() throws {
    for status in statuses {
        let row = try hosted(status)
        var session = LiveBuilder.session(row)
        LiveBuilder.offerMove(&session, row: row)
        #expect(session.abilities.contains(.move) == (status == "idle"), "\(status)")
        #expect((DaemonMoves.refusal(row) == nil) == (status == "idle"), "\(status)")
    }
}
