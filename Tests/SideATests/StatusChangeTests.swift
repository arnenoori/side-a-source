import Foundation
@testable import SideA
import Testing

@MainActor @Test func pacedWorkRunsAtOnceAndOnceMoreForWhatCameMeanwhile() async {
    var started = 0, running = 0, most = 0
    var gate: CheckedContinuation<Void, Never>?
    let paced = Paced(spacing: .milliseconds(1)) {
        started += 1; running += 1; most = max(most, running)
        await withCheckedContinuation { gate = $0 }
        running -= 1
    }
    paced.run()
    await settle()
    #expect(started == 1)
    for _ in 0..<5 { paced.run() }
    await settle()
    #expect(started == 1)
    gate?.resume()
    #expect(await eventually { started == 2 })
    gate?.resume()
    #expect(await eventually { running == 0 })
    // Five asks made one more run, and one that comes later still gets its own.
    #expect(started == 2)
    paced.run()
    #expect(await eventually { started == 3 })
    gate?.resume()
    #expect(most == 1)
}

@MainActor @Test func pacedWorkRestsBetweenRuns() async {
    var starts: [ContinuousClock.Instant] = []
    let paced = Paced(spacing: .milliseconds(200)) { starts.append(.now) }
    paced.run()
    #expect(await eventually { starts.count == 1 })
    paced.run()
    #expect(await eventually { starts.count == 2 })
    if starts.count == 2 { #expect(starts[1] - starts[0] >= .milliseconds(200)) }
}

@MainActor @Test func aStatusFileIsLookedAtWithoutTheTranscriptsWait() async {
    let sessions = AccountStore.forTest().sessions
    var looks = 0
    sessions.liveLooks = Paced(spacing: .milliseconds(1)) { looks += 1 }
    sessions.filesChanged(["/Users/you/.claude/sessions/12.json"])
    await settle()
    #expect(looks == 1)
    #expect(sessions.changeTask == nil)
    // Nor does it wait for transcripts already on their way.
    sessions.indexedAt = .now
    sessions.filesChanged(["/Users/you/.claude/projects/site/abc.jsonl"])
    #expect(sessions.changeTask != nil)
    #expect(await eventually {
        sessions.filesChanged(["/Users/you/.claude/sessions/12.json"])
        return looks >= 2
    })
}

@MainActor @Test func aTranscriptSeenByALookSinceItChangedIsNotLookedAtAgain() async {
    let store = AccountStore.forTest()
    var indexed: [[String]] = []
    store.testBridge = { args in
        indexed.append(args)
        return Data(#"{"remaining":0,"indexed":1,"sessions":1}"#.utf8)
    }
    let sessions = store.sessions, rollout = "/Users/you/.codex/sessions/2026/12/24/rollout-1.jsonl"
    sessions.indexedAt = .now - .seconds(60)
    sessions.filesChanged([rollout])
    await sessions.refreshLive()
    let seen = sessions.lookedAt
    #expect(await eventually { indexed.count == 1 })
    #expect(sessions.lookedAt == seen)
    #expect(await eventually { sessions.changeTask == nil })
    // One nothing has looked at since is, before it is indexed.
    sessions.indexedAt = .now - .seconds(60)
    sessions.filesChanged([rollout])
    #expect(await eventually { indexed.count == 2 })
    #expect(sessions.lookedAt > seen)
}
