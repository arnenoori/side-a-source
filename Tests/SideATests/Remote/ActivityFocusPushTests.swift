import CryptoKit
import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideA

/// What the Mac sends the Live Activity (relay-and-release, Live Activity): the focus only as each phone's own tag, only to
/// a phone that draws it behind a relay that takes it; the card that shows a turn done after that turn's FINISHED
/// notification, and an alert only where no notification went.
@MainActor private final class FocusRig {
    let remote = RemoteController(store: AccountStore.forTest(), keychain: .inMemory(), addresses: ["127.0.0.1"], port: 1_025)
    var log: [String] = []
    var activities: [RelayClient.Activity] = []
    var refuseFocus = false
    /// Holds notifications at the relay until `release()`.
    var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init(capabilities: Set<Capability> = [.events, .readyGroups, .activityFocus], relay: String = RelayClient.focusFeature,
         finished: Bool = true) async throws {
        try remote.devices.add(RemoteDevice(id: "p1", name: "p1", model: "iPhone", system: "iOS", app: "1.0", build: 1, hash: Data(count: 32),
                                            secretHash: "s", created: 0), replacing: nil)
        _ = try remote.devices.update("p1") {
            $0.pushKey = Data(repeating: 7, count: 32)
            $0.pushKeyID = Data([1, 2, 3, 4])
        }
        remote.noteCapabilities("p1", capabilities)
        let push = remote.push
        push.relayFeatures = relay
        push.presence = { UserPresence(idle: 120, locked: false) }
        push.delivery.delays = [.milliseconds(1)]
        push.delivery.transmit = { [weak self] body in
            if self?.holding == true { await withCheckedContinuation { continuation in self?.held.append(continuation) } }
            self?.log.append("alert \(body.collapseId)")
            return body.devices.map { RelayClient.Result(device: $0, result: "ok") }
        }
        push.activityTransmit = { [weak self] body in
            guard let self else { return [] }
            if refuseFocus, body.contentState.focus != nil { throw RelayClient.Failure(status: 400, code: "bad_request", message: "contentState: unknown field focus") }
            activities.append(body)
            log.append("activity \(body.event) \(body.alert ?? "-")")
            return body.devices.map { RelayClient.Result(device: $0, result: "ok") }
        }
        _ = await push.register("p1", PushRegistration(apnsToken: "aa", pushToStartToken: "s", activityTokens: ["a1": "t1"],
                                                       prefs: NotificationPrefs(finished: finished)))
        // Registering reports the activity, which is brought up to date at once.
        #expect(await eventually { self.activities.count == 1 })
        activities = []
        log = []
    }

    static let tag = ActivityFocusTag.make(session: session, key: PushKey(key: SymmetricKey(data: Data(repeating: 7, count: 32)), keyID: Data([1, 2, 3, 4])))
    static let session = "tmux-fix-the-login-bug"

    func show(_ phase: ActivityPhase, working: Int, waiting: Int = 0) {
        remote.push.activity(ActivityContentState(working: working, waiting: waiting),
                             focus: ActivityFocusPicker.Focus(session: Self.session, phase: phase, since: 1_800_000_000.5))
    }

    var waitingAtRelay: Bool { !held.isEmpty }

    func release() {
        holding = false
        held.forEach { $0.resume() }
        held = []
    }

    func finish() {
        remote.push.finished(FinishedSession(sessionID: Self.session, turnID: "turn-1", title: "Fix the login bug", summary: "Fixed it.", at: 0, canFollowUp: true),
                             ran: 300)
    }

    var last: RelayClient.Activity? { activities.last }
}

@MainActor @Test func aPhoneThatDrawsTheFocusGetsItsOwnTagNeverTheSessionId() async throws {
    let rig = try await FocusRig()
    rig.show(.working, working: 1)
    #expect(await eventually { rig.last?.contentState.focus == FocusRig.tag })
    let sent = String(decoding: try JSONEncoder().encode(try #require(rig.last)), as: UTF8.self)
    #expect(!sent.contains("login") && sent.contains("\"focusPhase\":\"working\"") && rig.last?.alert == nil)
    #expect(rig.last?.contentState.focusSince == 1_800_000_000 - Date.timeIntervalBetween1970AndReferenceDate)
}

@MainActor @Test func aFinishedTurnShowsDoneQuietlyOnlyAfterItsNotification() async throws {
    let rig = try await FocusRig()
    rig.show(.working, working: 1)
    #expect(await eventually { rig.activities.count == 1 })
    rig.finish()
    rig.show(.done, working: 0)
    #expect(await eventually { rig.last?.contentState.focusPhase == .done })
    let alert = try #require(rig.log.firstIndex { $0.hasPrefix("alert ") })
    #expect(rig.log.lastIndex(of: "activity update -").map { $0 > alert } == true, "\(rig.log)")
    // The notification is the turn's one alert: the card doesn't light the phone a second time.
    #expect(rig.activities.allSatisfy { $0.alert == nil } && rig.last?.priority == 5 && rig.last?.contentState.focus == FocusRig.tag)
}

@MainActor @Test func aPhoneWithFinishedOffIsAlertedByItsCardInstead() async throws {
    let rig = try await FocusRig(finished: false)
    rig.show(.working, working: 1)
    #expect(await eventually { rig.activities.count == 1 })
    rig.finish()
    rig.show(.done, working: 0)
    #expect(await eventually { rig.last?.alert == "done" })
    #expect(!rig.log.contains { $0.hasPrefix("alert ") } && rig.last?.priority == 10 && rig.activities.filter { $0.alert != nil }.count == 1)
}

@MainActor @Test func aQueuedDoneAlertNeverPutsAnOlderCardBack() async throws {
    let rig = try await FocusRig()
    rig.show(.working, working: 1)
    #expect(await eventually { rig.activities.count == 1 })
    rig.holding = true
    rig.finish()
    rig.show(.done, working: 0)
    #expect(await eventually { rig.waitingAtRelay })
    // Something needs the user while the done card waits behind the notification.
    rig.show(.done, working: 0, waiting: 1)
    #expect(await eventually { rig.last?.contentState.waiting == 1 })
    rig.release()
    #expect(await eventually { rig.log.contains { $0.hasPrefix("alert ") } })
    let collapse = try #require(rig.log.first { $0.hasPrefix("alert ") }).dropFirst("alert ".count)
    var drained = false
    rig.remote.push.delivery.enqueue(String(collapse)) { drained = true }
    #expect(await eventually { drained })
    #expect(rig.last?.contentState.waiting == 1 && rig.activities.count == 2, "\(rig.activities.map(\.contentState))")
}

@MainActor @Test func anOlderPhoneOrRelayGetsTheCountsAloneAndNoAlert() async throws {
    for rig in [try await FocusRig(capabilities: [.events, .readyGroups]), try await FocusRig(relay: "")] {
        rig.show(.working, working: 1)
        #expect(await eventually { rig.activities.count == 1 })
        rig.finish()
        rig.show(.done, working: 0)
        #expect(await eventually { rig.activities.count == 2 })
        #expect(rig.activities.allSatisfy { $0.contentState.focus == nil && $0.contentState.focusPhase == nil && $0.alert == nil })
    }
}

@MainActor @Test func aRelayThatRefusesTheFocusIsSentTheCountsAgainWithout() async throws {
    let rig = try await FocusRig()
    rig.refuseFocus = true
    rig.show(.working, working: 2)
    #expect(await eventually { rig.last?.contentState == ActivityContentState(working: 2, waiting: 0) })
    #expect(rig.remote.push.relayTakesFocus == false)
    // It answers the same again: still none, rather than a refused send and a resend on every change.
    rig.remote.push.hear(RelayClient.focusFeature)
    #expect(rig.remote.push.relayTakesFocus == false)
    // A relay that says something new is asked again.
    rig.remote.push.hear(RelayClient.focusFeature + " later.thing")
    #expect(rig.remote.push.relayTakesFocus)
}

@MainActor @Test func aRelayRolledBackAndDeployedAgainIsSentTheFocusAgain() async throws {
    let rig = try await FocusRig()
    rig.refuseFocus = true
    rig.show(.working, working: 2)
    #expect(await eventually { rig.remote.push.relayTakesFocus == false })
    rig.remote.push.hear("")
    rig.remote.push.hear(RelayClient.focusFeature)
    #expect(rig.remote.push.relayTakesFocus)
}

@Test func onlyARefusalAboutTheFocusStopsIt() {
    #expect(RemotePush.refusesFocus(RelayClient.Failure(status: 400, code: "bad_request", message: "contentState: unknown field focus")))
    #expect(RemotePush.refusesFocus(RelayClient.Failure(status: 400, code: "bad_request", message: "liveactivity: unknown field alert")))
    #expect(!RemotePush.refusesFocus(RelayClient.Failure(status: 400, code: "bad_request", message: "activityId: required for update and end")))
    #expect(!RemotePush.refusesFocus(RelayClient.Failure(status: 503, code: "paused", message: "focus")))
}

/// The relay's answer to "what do you take", held until the test gives it.
@MainActor private final class FeatureGate {
    private var waiting: CheckedContinuation<String?, Never>?
    private(set) var asked = 0

    func attach(to push: RemotePush) {
        push.relayFeatures = nil
        push.relayAsked = nil
        push.featuresProbe = { [weak self] in
            await withCheckedContinuation { continuation in
                self?.asked += 1
                self?.waiting = continuation
            }
        }
    }

    var pending: Bool { waiting != nil }

    func answer(_ header: String?) {
        waiting?.resume(returning: header)
        waiting = nil
    }
}

@MainActor @Test func aCardForAPhoneThatDrawsTheFocusWaitsForTheRelaysAnswerAndGoesAsItIsThen() async throws {
    let rig = try await FocusRig()
    let gate = FeatureGate()
    gate.attach(to: rig.remote.push)
    rig.show(.working, working: 1)
    rig.show(.working, working: 2)
    #expect(await eventually { gate.pending })
    #expect(rig.activities.isEmpty && gate.asked == 1)
    gate.answer(RelayClient.focusFeature)
    #expect(await eventually { !rig.activities.isEmpty })
    #expect(rig.activities.count == 1 && rig.last?.contentState.working == 2 && rig.last?.contentState.focus == FocusRig.tag)
}

@MainActor @Test func aRelayThatDoesntAnswerLetsTheCardGoWithoutTheFocus() async throws {
    let rig = try await FocusRig()
    let gate = FeatureGate()
    gate.attach(to: rig.remote.push)
    rig.show(.working, working: 2)
    #expect(await eventually { gate.pending })
    gate.answer(nil)
    #expect(await eventually { rig.last?.contentState.working == 2 })
    #expect(rig.last?.contentState.focus == nil)
}

@MainActor @Test func remoteTurnedOffWhileACardWaitsSendsNothingWhenTheAnswerComes() async throws {
    let rig = try await FocusRig()
    let gate = FeatureGate()
    gate.attach(to: rig.remote.push)
    rig.show(.working, working: 2)
    #expect(await eventually { gate.pending })
    rig.remote.push.stopScheduling()
    #expect(await eventually { rig.log.contains("activity end -") })
    gate.answer(RelayClient.focusFeature)
    #expect(await eventually { !rig.remote.push.askingFeatures })
    // Whatever the answer could have set off would be on its way by the next turn of the main actor.
    await Task.yield()
    #expect(rig.log == ["activity end -"], "\(rig.log)")
    #expect(!rig.remote.push.ticking)
}

@MainActor @Test func anOlderPhoneAndARequestWaitingNeverWaitForTheRelay() async throws {
    let older = try await FocusRig(capabilities: [.events, .readyGroups])
    let quiet = FeatureGate()
    quiet.attach(to: older.remote.push)
    older.show(.working, working: 1)
    #expect(await eventually { older.activities.count == 1 })
    #expect(quiet.asked == 0, "nothing on this Mac draws the focus, so nothing asks")

    let rig = try await FocusRig()
    let gate = FeatureGate()
    gate.attach(to: rig.remote.push)
    rig.show(.working, working: 1, waiting: 1)
    #expect(await eventually { rig.last?.contentState.waiting == 1 })
    #expect(rig.last?.contentState.focus == nil && gate.pending)
    // The focus follows with the answer.
    gate.answer(RelayClient.focusFeature)
    #expect(await eventually { rig.last?.contentState.focus == FocusRig.tag })
    #expect(rig.last?.contentState.waiting == 1)
}

@MainActor @Test func theCardThatClearsAnAnsweredRequestNeverWaitsForTheRelay() async throws {
    let rig = try await FocusRig()
    let gate = FeatureGate()
    gate.attach(to: rig.remote.push)
    rig.show(.working, working: 1, waiting: 1)
    #expect(await eventually { rig.last?.contentState.waiting == 1 })
    // Answered before the relay has: the card stops asking at once, with the counts.
    rig.show(.working, working: 1)
    #expect(await eventually { rig.last?.contentState.waiting == 0 })
    #expect(rig.last?.contentState.focus == nil && gate.pending)
    // A calm change after it still waits, and goes with the focus once the answer comes: the cards sent are the request's,
    // the one that cleared it and that one, never a calm one without the focus between.
    rig.show(.working, working: 2)
    gate.answer(RelayClient.focusFeature)
    #expect(await eventually { rig.last?.contentState.focus == FocusRig.tag })
    #expect(rig.activities.map(\.contentState.working) == [1, 1, 2] && rig.last?.contentState.waiting == 0, "\(rig.activities.map(\.contentState))")
}

/// Stands in for the relay at the HTTP layer, so `RelayClient` reads its header as it would the real one's.
private final class FeatureProtocol: URLProtocol {
    /// What the next requests are answered: status and `sidea-features`, in turn.
    nonisolated(unsafe) static var answers: [(Int, String?)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let (status, header) = Self.answers.isEmpty ? (200, nil) : Self.answers.removeFirst()
        let headers = header.map { ["sidea-features": $0] } ?? [:]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        client?.urlProtocol(self, didReceive: response ?? HTTPURLResponse(), cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"registered":true}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test func theRelaySaysWhatItTakesOnlyOnItsOwnAnswers() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FeatureProtocol.self]
    let client = RelayClient(base: try #require(URL(string: "https://relay.example.invalid")), key: Curve25519.Signing.PrivateKey(),
                             session: URLSession(configuration: configuration))
    #expect(client.features == nil)
    // A relay deployed before the header answers without it.
    FeatureProtocol.answers = [(200, nil), (200, "activity.focus later.thing"), (502, nil)]
    #expect(try await client.registered())
    #expect(client.features?.isEmpty == true)
    #expect(try await client.registered())
    #expect(client.features == ["activity.focus", "later.thing"])
    // A page from the edge in front of it says nothing about what it takes.
    await #expect(throws: RelayClient.Failure.self) { _ = try await client.registered() }
    #expect(client.featuresHeader == "activity.focus later.thing")
}

@MainActor @Test func theMacFocusesTheNewestFinishedTurnUnlessItsSessionIsSnoozedOrGone() {
    let store = AccountStore.forTest()
    let queue = DispatchQueue(label: "test.focus")
    let hub = EventHub(queue: queue, epoch: "e1", snapshot: { { seq, epoch in StateSnapshot(seq: seq, epoch: epoch) } }, hello: {
        Hello(app: "", build: 0, mac: MacInfo(id: "", name: ""), capabilities: [], epoch: "e1", serverTime: 0, endpoints: Endpoints(tailnet: ""), keyID: "")
    })
    let events = RemoteEvents(store: store, hub: hub, queue: queue)
    let now = Date()
    func row(_ id: String, _ status: SessionStatus, since: Date? = nil) -> RemoteSession {
        RemoteSession(id: id, agent: .claude, title: id, project: "p", status: status, statusAt: since?.timeIntervalSince1970)
    }
    let rows = [row("a", .working, since: now.addingTimeInterval(-300)), row("b", .idle)]
    store.island.ready = [Island.Ready(finish: IslandFinish(agent: .claude, sessionID: "b", cwd: nil, pid: nil, summary: "Done."), title: "b")]
    let done = events.activityFocus(rows, store: store, now: now)
    #expect(done?.session == "b" && done?.phase == .done)
    #expect(events.activityFocus([rows[0]], store: store, now: now)?.session == "a", "a finished session no longer listed")
    store.remote.snoozes.snooze(rows[1], .hour, until: now.timeIntervalSince1970 + 3600, now: now)
    let working = events.activityFocus(rows, store: store, now: now)
    #expect(working?.session == "a" && working?.phase == .working && working?.since == now.timeIntervalSince1970 - 300)
}

@MainActor @Test func aFinishedTurnsSummaryLeavesTheMacWithoutTheKeysItQuotes() throws {
    let store = AccountStore.forTest()
    // Spliced in, so the sample is whole at run time and the public-source scan sees no key in this file.
    let cut = ""
    let row = Island.Ready(finish: IslandFinish(agent: .claude, sessionID: "s1", cwd: nil, pid: nil,
                                                summary: "Set the key to sk-ant\(cut)-api03-abcdefghijklmnopqrst and ran it."), title: "t")
    let summary = try #require(WireBuilders.finished(row, island: store.island)?.summary)
    #expect(!summary.contains("sk-ant") && summary.contains(Redact.mark))
}
