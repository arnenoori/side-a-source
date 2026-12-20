import Foundation
@testable import SideACore
import Testing

private struct RoutingTrace {
    enum Event: CaseIterable { case current, alternate, signedOut, resting, expiry }
    var router = PoolRouter()
    var rests = PoolRests()
    var now = 10_000.0
    var last: String?
    var usedAt = 0.0

    mutating func apply(_ event: Event, _ trace: Comment) {
        now += event == .expiry ? Pool.affinity : 1
        let available = event == .signedOut || event == .resting ? ["you"] : ["alex", "you"]
        let pick = event == .alternate ? "you" : available[0]
        if event == .resting {
            rests.rest("alex", until: now + 3_600, at: now, limit: true)
            let old = rests.end("alex", readAt: now, now: now)
            let fresh = rests.end("alex", readAt: now + 1, now: now + 1)
            #expect(!old && fresh, trace)
        }
        let affinity = last.flatMap { available.contains($0) && now - usedAt < Pool.affinity ? $0 : nil }
        let result = router.route(session: "session", now: now, usable: available.contains) { pick }
        #expect(result == affinity ?? pick, trace)
        #expect(router.conversations == [affinity ?? pick: 1], trace)
        last = result
        usedAt = now
    }
}

@Test func routingKeepsOnlyUsableAffinityAndRestsHaveBounds() {
    StateExplorer.fuzz(RoutingTrace.init, seeds: [1, 97, 2026], steps: 120, event: {
        RoutingTrace.Event.allCases[$0.index(RoutingTrace.Event.allCases.count)]
    }) { $0.apply($1, $2) }

    for retry in [-1, 0, 59, 60, 61, 3600] {
        let headers = HTTPHeaders([("Retry-After", String(retry))])
        #expect(Pool.retryAt(headers, now: 100) == Double(100 + max(60, retry)))
        #expect(Pool.codexRetryAt(headers, now: 100) == Double(100 + max(60, retry)))
    }
    var rests = PoolRests()
    rests.rest("alex", until: 15000, at: 10100, limit: true)
    for (now, expected) in [(10159.0, nil), (10160, "alex"), (10219, nil), (11059, nil), (11060, "alex")] {
        let result = rests.probe(["alex": 15000], now: now)
        #expect(result == expected)
    }
}

@Test func stoppedSessionsHaveBoundedContinuationAndExpiry() {
    for ready in [false, true] {
        var stopped = StoppedSessions()
        var attempts = 0
        stopped.refuse("s", .claude, at: 100)
        for tick in 0..<80 {
            let now = 100 + Double(tick) * StoppedSessions.again
            let due = stopped.due(now: now, idle: ["s"]) { _ in ready }
            #expect(due.isEmpty || due == ["s"])
            attempts += due.count
            #expect(attempts <= StoppedSessions.ceiling)
        }
        #expect(attempts == (ready ? StoppedSessions.ceiling : 0))
        let expired = stopped.due(now: 100 + StoppedSessions.forget, idle: ["s"]) { _ in true }
        #expect(expired.isEmpty && stopped.isEmpty)
    }
}

@Test func upstreamOnlyAcceptsPathsOnTheConfiguredAPI() throws {
    let base = try #require(URL(string: "https://api.anthropic.com"))
    let loopback = try #require(URL(string: "http://127.0.0.1:9"))
    #expect(Pool.upstream("/v1/messages?beta=true", base: base)?.absoluteString == "https://api.anthropic.com/v1/messages?beta=true")
    #expect(Pool.upstream("/v1/messages/count_tokens", base: loopback)?.absoluteString == "http://127.0.0.1:9/v1/messages/count_tokens")
    for target in ["//evil.example/v1/messages", "/v1/../../x", "https://evil.example/v1/m", "/api/oauth/profile", "/v1\\@evil.example/", "/", "",
                   "/v1/m#frag", "/v1/../api/oauth/profile", "/v1/%2e%2e/api/oauth/profile"] {
        #expect(Pool.upstream(target, base: base) == nil, "\(target)")
    }
    let codex = try #require(URL(string: "https://chatgpt.com/backend-api"))
    #expect(Pool.upstream("/codex/responses", base: codex, prefix: "/codex/")?.absoluteString == "https://chatgpt.com/backend-api/codex/responses")
    #expect(Pool.upstream("/codex/../me", base: codex, prefix: "/codex/") == nil)
    #expect(Pool.upstream("/v1/messages", base: codex, prefix: "/codex/") == nil)
}
