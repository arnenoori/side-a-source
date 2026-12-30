import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

private enum PushEvent: CaseIterable { case ask, destructive, advance, resolve, lock, unlock, off }

@MainActor @Test func clockedSchedulerTracesMatchTheIndependentPendingModel() {
    // Reduce the generator to an event choice. Keeping the seed and step makes a failed trace reproducible.
    let remote = AccountStore.forTest().remote
    for seed: UInt64 in [1, 17, 99] {
        var random = seed
        var second = 0
        var presence = UserPresence(idle: 0, locked: false)
        var scheduler = PushScheduler()
        var pending: [String: Int] = [:]
        for step in 0..<150 {
            random = random &* 6364136223846793005 &+ 1
            let event = PushEvent.allCases[Int((random >> 32) % UInt64(PushEvent.allCases.count))]
            let now = Date(timeIntervalSince1970: Double(second))
            var actual: [PushScheduler.Action]
            switch event {
            case .ask:
                pending["ask"] = second + 10
                actual = scheduler.add("ask", .ask(destructive: false), now: now, presence: presence)
            case .destructive:
                pending["urgent"] = second
                actual = scheduler.add("urgent", .ask(destructive: true), now: now, presence: presence)
            case .advance:
                second += 5
                presence.idle += 5
                actual = scheduler.tick(now: now + 5, presence: presence)
            case .lock, .unlock:
                presence = UserPresence(idle: 0, locked: event == .lock)
                actual = scheduler.tick(now: now, presence: presence)
            case .resolve:
                pending["ask"] = nil
                scheduler.resolve("ask")
                actual = scheduler.tick(now: now, presence: presence)
            case .off:
                pending = [:]
                scheduler = PushScheduler()
                actual = scheduler.tick(now: now, presence: presence)
            }
            let due = presence.locked || presence.idle >= 60 ? pending.keys.filter { pending[$0, default: .max] <= second }.sorted() : []
            let sent = actual.compactMap { action -> String? in
                if case .send(let id) = action { return id }
                return nil
            }
            #expect(sent.sorted() == due && actual.count == due.count, "seed \(seed), step \(step), \(event)")
            for id in due { pending[id] = nil }
        }
    }
    let push = remote.push
    push.presence = { UserPresence(idle: 0, locked: false) }
    push.limit(RemoteAccount(id: "alex", name: "alex", provider: .claude, ready: true), UsageWindow(id: "seven_day", label: "Weekly", percent: 100, resetsAt: 400), threshold: 100)
    #expect(push.scheduler.held.count == 1)
    push.stopScheduling()
    #expect(push.scheduler.held.isEmpty && push.scheduler.due.isEmpty && push.watched.isEmpty && push.unacknowledged.isEmpty)
}

/// Every run of four readings while someone is at the Mac. A week read as full by mistake used to reach the phone once they
/// left, though Side A had the right number by then, and the week's real warning later was taken for a repeat.
@MainActor @Test func aHeldLimitIsWhatTheLastReadingSays() {
    let push = AccountStore.forTest().remote.push
    push.presence = { UserPresence(idle: 0, locked: false) }
    let levels: [Double] = [0, 55, 89, 90, 95, 100]
    for run in 0..<Int(pow(Double(levels.count), 4)) {
        let trace = (0..<4).map { levels[run / Int(pow(Double(levels.count), Double($0))) % levels.count] }
        let account = RemoteAccount(id: "alex\(run)", name: "alex", provider: .claude, ready: true, active: true)
        var before = 0.0
        for percent in trace {
            push.limitRead(account, UsageWindow(id: "seven_day", label: "Weekly", percent: percent, resetsAt: 400), before: before)
            before = percent
            #expect(push.scheduler.held.count == (percent >= 90 ? 1 : 0), "\(trace) at \(percent)")
        }
        push.stopScheduling()
    }
}

@Test func watchingAndDismissalStayScopedAndBounded() {
    let now = Date(timeIntervalSince1970: 100)
    var dismissals = PushDismissals()
    for index in 0...PushDismissals.kept {
        let id = "r\(index)"
        let viewing = index.isMultiple(of: 2) ? "s1" : "other"
        let holds = PushWatching.holds(prefs: NotificationPrefs(), foreground: true, viewing: viewing, at: now - 40, now: now, session: "s1")
        #expect(holds == index.isMultiple(of: 2))
        dismissals.sent(id, to: holds ? ["you"] : ["you", "alex"])
    }
    #expect(dismissals.all.count == PushDismissals.kept && dismissals.showing("r0").isEmpty)
    let first = dismissals.settled("r1", answeredBy: "you")
    let again = dismissals.settled("r1", answeredBy: "you")
    #expect(first == ["alex"] && again.isEmpty)
}

@MainActor @Test func deliveryRetriesOnlyRetryingPhonesAndStopsAtTheBudget() async {
    for budget in 0...3 {
        let delivery = PushDelivery()
        delivery.delays = Array(repeating: .zero, count: budget)
        var sent: [[String]] = []
        var log: [String] = []
        delivery.log = { log.append($0) }
        delivery.transmit = { body in
            sent.append(body.devices)
            return body.devices.map { .init(device: $0, result: $0 == "alex" ? "retry" : "ok") }
        }
        let body = RelayClient.Send(devices: ["alex", "you"], kind: "alert", category: "request", collapseId: "r1", priority: 10,
                                    expiresIn: 60, sound: true, level: "active", sealed: ["alex": "fictional-ciphertext"])
        let result = await withCheckedContinuation { continuation in
            delivery.alert(body, kind: "request", reason: "away", alive: { true }) { continuation.resume(returning: $0) }
        }
        #expect(result == ["you": "ok", "alex": "gave-up"])
        #expect(sent == [["alex", "you"]] + Array(repeating: ["alex"], count: budget))
        #expect(log.count == 2 && log.allSatisfy { !$0.contains("fictional-ciphertext") && !$0.contains("\n") })
    }
}

/// The relay was away, and the phone was unpaired before the next try: it still has its key and would show the request.
@MainActor @Test func aRetryLeavesOutAPhoneUnpairedMeanwhile() async {
    let delivery = PushDelivery()
    delivery.delays = [.zero]
    var paired: Set<String> = ["alex", "you"], sent: [[String]] = []
    delivery.paired = { paired.contains($0) }
    delivery.transmit = { body in
        sent.append(body.devices)
        if paired.count == 1 { return body.devices.map { .init(device: $0, result: "ok") } }
        paired = ["you"]
        throw RelayClient.Failure.unreachable
    }
    let body = RelayClient.Send(devices: ["alex", "you"], kind: "alert", category: "request", collapseId: "r1")
    let result = await withCheckedContinuation { continuation in
        delivery.alert(body, kind: "request", reason: "away", alive: { true }) { continuation.resume(returning: $0) }
    }
    #expect(sent == [["alex", "you"], ["you"]])
    #expect(result == ["alex": "settled", "you": "ok"])
}

@Test func lockAndGraceAreIndependentAtTheirExactBoundaries() {
    let start = Date(timeIntervalSince1970: 100)
    for locked in [false, true] {
        for idle in [59.0, 60] {
            var scheduler = PushScheduler()
            let presence = UserPresence(idle: idle, locked: locked)
            let away = locked || idle == 60
            let routine = scheduler.add("ask", .ask(destructive: false), now: start, presence: presence)
            let urgent = scheduler.add("urgent", .ask(destructive: true), now: start, presence: presence)
            #expect(routine.isEmpty && urgent == (away ? [.send("urgent")] : []))
            let early = scheduler.tick(now: start + 9, presence: presence)
            let ready = scheduler.tick(now: start + 10, presence: presence)
            #expect(early.isEmpty && ready == (away ? [.send("ask")] : []))
        }
    }
}
