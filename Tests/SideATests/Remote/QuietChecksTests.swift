import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

private let pullURL = "https://github.com/alex/site/pull/7"

@MainActor private final class FakeGitHub {
    let pulls = PullRequests()
    private(set) var asked = 0
    private var answer = ""

    init() {
        pulls.gh = { "/usr/bin/true" }
        pulls.run = { [weak self] _, _ in await self?.reply() ?? .init() }
    }

    func says(_ state: String, checks: String = #"{"status":"COMPLETED","conclusion":"SUCCESS"}"#) {
        answer = #"{"number":7,"title":"Faster","state":"\#(state)","isDraft":false,"statusCheckRollup":[\#(checks)]}"#
    }

    private func reply() -> ProcessRunner.Result {
        asked += 1
        return .init(status: 0, output: Data(answer.utf8))
    }

    /// One look at `now`, and how often GitHub had been asked once its answer was in.
    func look(at now: Date, watched: Bool = true) async -> Int {
        _ = pulls.pull(pullURL, watched: watched, now: now)
        _ = await eventually { pulls.running.isEmpty }
        return asked
    }
}

@MainActor @Test func aMergedPullRequestIsNotAskedAboutAgain() async {
    let github = FakeGitHub(), start = Date()
    github.says("OPEN")
    #expect(await github.look(at: start) == 1)
    #expect(await github.look(at: start + 59) == 1)
    // Merged while its checks still run: asked until they end, or its dot would stay amber.
    github.says("MERGED", checks: #"{"status":"IN_PROGRESS","conclusion":""}"#)
    #expect(await github.look(at: start + 60) == 2)
    #expect(github.pulls.pull(pullURL, now: start + 61)?.checks == .pending)
    github.says("MERGED")
    #expect(await github.look(at: start + 120) == 3)
    #expect(await github.look(at: start + 86_400) == 3)
    let shown = github.pulls.pull(pullURL, now: start + 86_400)
    #expect(shown?.state == .merged && shown?.checks == .passing && shown?.title == "Faster")
}

@MainActor @Test func aClosedPullRequestIsAskedAboutEveryTenMinutes() async {
    let github = FakeGitHub(), start = Date()
    github.says("CLOSED")
    #expect(await github.look(at: start) == 1)
    #expect(await github.look(at: start + 599) == 1)
    github.says("OPEN")
    #expect(await github.look(at: start + 600) == 2)
    #expect(await github.look(at: start + 660) == 3)
}

@MainActor @Test func aPullRequestNobodyLooksAtIsAskedAboutEveryTenMinutes() async {
    let github = FakeGitHub(), start = Date()
    github.says("OPEN")
    #expect(await github.look(at: start, watched: false) == 1)
    #expect(await github.look(at: start + 599, watched: false) == 1)
    // A phone connects, or the Sessions window opens.
    #expect(await github.look(at: start + 61, watched: true) == 2)
    #expect(await github.look(at: start + 660, watched: false) == 2)
    #expect(await github.look(at: start + 661, watched: false) == 3)
}

@MainActor @Test func aNetworkReportedUnchangedDoesNotAskTailscaleAgain() async throws {
    let controller = RemoteController(store: AccountStore.forTest(), keychain: try TestKeychain().store)
    controller.on = true
    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func up() { lock.withLock { count += 1 } }
    }
    let asked = Count()
    controller.probe = { asked.up(); return TailscaleStatus(state: .ready) }
    let home = RemoteAddresses(tailnet: ["100.64.0.9"], lan: ["192.168.1.5"])
    controller.networkReported(.init(path: nil, addresses: home))
    #expect(await eventually { asked.value == 1 })
    controller.networkReported(.init(path: nil, addresses: home))
    controller.networkReported(.init(path: nil, addresses: home))
    await settle()
    #expect(asked.value == 1)
    // Tailscale's address went, and then the Mac joined another Wi-Fi network.
    controller.networkReported(.init(path: nil, addresses: RemoteAddresses(lan: ["192.168.1.5"])))
    #expect(await eventually { asked.value == 2 })
    controller.networkReported(.init(path: nil, addresses: RemoteAddresses(lan: ["10.0.0.5"])))
    #expect(await eventually { asked.value == 3 })
    // A Mac that wakes asks whatever the network says.
    controller.macDidWake()
    #expect(await eventually { asked.value == 4 })
    // Turned off and on again, the first report counts as new.
    controller.tearDown()
    controller.networkReported(.init(path: nil, addresses: RemoteAddresses(lan: ["10.0.0.5"])))
    #expect(await eventually { asked.value == 5 })
}
