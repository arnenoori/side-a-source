import Foundation
@testable import SideACore
import SideAProtocol
import Testing

/// Each question asked of a status, for every status there is, one no agent writes yet and none at all.
@Test func eachStatusAnswersEveryQuestionOnce() throws {
    // Working, waiting, idle, at work.
    let questions: [String: [Bool]] = [
        "busy": [true, false, false, true], "waiting": [false, true, false, false], "idle": [false, false, true, false],
        "shell": [false, false, false, true], "stopped": [false, false, false, false], "unknown": [false, false, false, false],
        "compacting": [false, false, false, false], "": [false, false, false, false],
    ]
    let wire: [String: SessionStatus] = [
        "busy": .working, "waiting": .waiting, "idle": .idle, "shell": .idle, "stopped": .unknown, "unknown": .unknown,
        "compacting": SessionStatus(rawValue: "compacting"), "": SessionStatus(rawValue: ""),
    ]
    #expect(Set(questions.keys) == Set(wire.keys))
    for (word, answers) in questions {
        let status = try JSONDecoder().decode(LiveStatus.self, from: JSONEncoder().encode(word))
        #expect(status.rawValue == word)
        #expect([status.isWorking, status.isWaiting, status.isIdle, status.isAtWork] == answers, "\(word)")
        #expect(status.wire == wire[word], "\(word)")
    }
}
