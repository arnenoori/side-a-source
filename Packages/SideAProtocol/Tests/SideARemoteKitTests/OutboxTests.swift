import Foundation
@testable import SideARemoteKit
import SideAProtocol
import SideAProtocolFixtures
import SQLite3
import Testing

private let rid = "5e6f7a8b-9c0d-4e1f-8a2b-3c4d5e6f7a8b"

@Test func itemsSurviveANewOutboxOnTheSameFile() async throws {
    let (outbox, file) = try temporaryOutbox()
    let item = Outbox.Item(id: "\(rid):allow", macID: "mac1", path: "/v1/requests/\(rid)/answer", body: Data("{}".utf8), createdAt: 1, expiresAt: 2)
    try await outbox.enqueue(item)
    try await outbox.enqueue(item)
    try await outbox.enqueue(Outbox.Item(id: "b", macID: "mac2", path: "/v1/sessions/s/interrupt", createdAt: 0, expiresAt: 2))
    let again = try Outbox(file: file)
    #expect(await again.items(for: "mac1") == [item])
    #expect(item.answering == rid)
    var tried = item
    tried.attempts = 2
    await again.update(tried)
    #expect(await outbox.items(for: "mac1").first?.attempts == 2)
    await outbox.remove(item.id)
    #expect(await again.items(for: "mac1").isEmpty)
    #expect(await again.items(for: "mac2").count == 1)
}

private func live(_ mac: FakeMac, outbox: Outbox) async throws -> (SyncEngine, FakeSocket) {
    let sync = try engine(mac, outbox: outbox)
    await sync.start()
    let socket = try await mac.socket(0)
    try socket.push(fixture: "ServerEvent.welcome")
    try socket.push(fixture: "ServerEvent.snapshot")
    try await until("snapshot") { await sync.state.seq == 41 }
    return (sync, socket)
}

@Test func anAnswerIsOptimisticAndDeliveredWithItsKey() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    mac.respond { _ in .init(status: 503) }
    let (sync, _) = try await live(mac, outbox: outbox)
    let item = await sync.answer(rid, .allow(confirmDestructive: false))
    #expect(item.id == "\(rid):allow")
    let optimistic = await sync.state
    #expect(optimistic.requests[rid] == nil && optimistic.pending.map(\.id) == [item.id])
    try await until("retries") { mac.calls.count >= 3 }
    #expect(Set(mac.calls.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }) == [item.id])
    #expect(String(decoding: mac.calls[0].httpBody ?? Data(), as: UTF8.self) == #"{"answer":{"confirmDestructive":false,"kind":"allow"}}"#)
    #expect(await outbox.items(for: "mac1").first?.attempts ?? 0 >= 2)

    let resolution = try Fixtures.data("RequestResolution.device")
    mac.respond { _ in .init(body: resolution) }
    try await until("delivered") { await sync.state.outcomes[item.id] == .delivered(resolution) }
    #expect(await sync.state.pending.isEmpty)
    #expect(await sync.state.requests[rid] == nil)
    #expect(await outbox.items(for: "mac1").isEmpty)
    await sync.stop()
}

@Test func alreadyResolvedAndOtherRefusalsLeaveTheQueue() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    let resolved = json(ErrorBody(error: APIError(code: .alreadyResolved, message: "Answered on the Mac.", details: ["by": "mac"])))
    mac.respond { request in
        request.url!.path.hasSuffix("/answer") ? .init(status: 409, body: resolved)
            : .init(status: 409, body: json(ErrorBody(error: APIError(code: .sessionWaiting, message: "Answer the prompt first."))))
    }
    let (sync, _) = try await live(mac, outbox: outbox)
    let answer = await sync.answer(rid, .deny(message: nil))
    let reply = await sync.reply("s", RemoteReply(text: "go on"))
    try await until("outcomes") { await sync.state.outcomes.count == 2 }
    let state = await sync.state
    #expect(state.outcomes[answer.id] == .answeredElsewhere(nil))
    #expect(state.outcomes[reply.id] == .failed(APIError(code: .sessionWaiting, message: "Answer the prompt first.")))
    #expect(state.requests[rid] == nil && state.pending.isEmpty)
    await sync.stop()
}

@Test func aResolutionFromTheMacDropsAPendingAnswer() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    mac.respond { _ in .init(status: 0) }
    let (sync, socket) = try await live(mac, outbox: outbox)
    let item = await sync.answer(rid, .allow(confirmDestructive: false))
    let resolution = RequestResolution(requestID: rid, by: .terminal, at: 5)
    socket.push(42, .requestResolve(resolution))
    try await until("answered elsewhere") { await sync.state.outcomes[item.id] == .answeredElsewhere(resolution) }
    try await until("removed") { await outbox.items(for: "mac1").isEmpty }
    let state = await sync.state
    #expect(state.resolved[rid] == resolution && state.requests.isEmpty)
    await sync.stop()
}

@Test func anExpiredItemIsNotDelivered() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    try await outbox.enqueue(Outbox.Item(id: "old", macID: "mac1", path: "/v1/sessions/s/interrupt", createdAt: 0, expiresAt: 1))
    let (sync, _) = try await live(mac, outbox: outbox)
    try await until("dropped") { await sync.state.outcomes["old"] == .notDelivered }
    #expect(mac.calls.isEmpty)
    await sync.stop()
}

@Test func anExpiredItemSettlesWhereverTheConnectionStopped() async throws {
    let (outbox, _) = try temporaryOutbox()
    try await outbox.enqueue(Outbox.Item(id: "old", macID: "mac1", path: "/v1/sessions/s/reply", createdAt: 0, expiresAt: 1))
    let sync = try engine(FakeMac(), token: nil, outbox: outbox)
    await sync.start()
    // The outcome is recorded before the item leaves `pending`, so all three are waited for together.
    try await until("settled") {
        let state = await sync.state
        return state.outcomes["old"] == .notDelivered && state.connection == .unpaired && state.pending.isEmpty
    }
    await sync.stop()
}

@Test func anItemThatDoesNotDecodeDoesNotBlockTheOnesBehindIt() async throws {
    let (outbox, file) = try temporaryOutbox()
    try await outbox.enqueue(Outbox.Item(id: "good", macID: "mac1", path: "/v1/sessions/s/reply", createdAt: 5, expiresAt: 9))
    var db: OpaquePointer?
    #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
    let bad = "INSERT INTO outbox(id, mac, target, created, answer, item) VALUES('bad', 'mac1', 'session:s', 1, 0, x'7b7d')"
    #expect(sqlite3_exec(db, bad, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    #expect(await outbox.claim(for: "mac1", by: "me", now: 6)?.id == "good")
}

@Test func unauthorizedStopsDraining() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    mac.respond { _ in .init(status: 401, body: json(ErrorBody(error: APIError(code: .unauthorized, message: "Pair again.")))) }
    let (sync, _) = try await live(mac, outbox: outbox)
    let item = await sync.interrupt("s")
    try await until("unpaired") { await sync.state.connection == .unpaired }
    #expect(await outbox.items(for: "mac1").map(\.id) == [item.id])
}

@Test func twoProcessesEnqueueingAtOnceLoseNothingAndNeverClaimTheSameItem() async throws {
    let (one, file) = try temporaryOutbox()
    let two = try Outbox(file: file)
    await withTaskGroup(of: Void.self) { group in
        for index in 0..<40 {
            let outbox = index.isMultiple(of: 2) ? one : two
            group.addTask { try? await outbox.enqueue(Outbox.Item(id: "i\(index)", macID: "mac1", path: "/v1/sessions/s/reply", createdAt: Double(index), expiresAt: 99)) }
        }
    }
    #expect(await one.items(for: "mac1").count == 40)

    async let a = drainAll(one, owner: "app")
    async let b = drainAll(two, owner: "intent")
    let (claimedByOne, claimedByTwo) = await (a, b)
    #expect(Set(claimedByOne).isDisjoint(with: claimedByTwo) && claimedByOne.count + claimedByTwo.count == 40)

    try await one.enqueue(Outbox.Item(id: "stale", macID: "mac1", path: "/v1/sessions/s/reply", createdAt: 0, expiresAt: 99))
    #expect(await one.claim(for: "mac1", by: "dead", now: 1000)?.id == "stale")
    #expect(await two.claim(for: "mac1", by: "live", now: 1010) == nil)
    #expect(await two.claim(for: "mac1", by: "live", now: 1031)?.id == "stale")
}

private func drainAll(_ outbox: Outbox, owner: String) async -> [String] {
    var taken: [String] = []
    while let item = await outbox.claim(for: "mac1", by: owner, now: 1) {
        taken.append(item.id)
        await outbox.remove(item.id)
    }
    return taken
}

@Test func answersAreClaimedFirst() async throws {
    let (outbox, _) = try temporaryOutbox()
    try await outbox.enqueue(Outbox.Item(id: "reply", macID: "mac1", path: "/v1/sessions/s/reply", createdAt: 1, expiresAt: 99))
    try await outbox.enqueue(Outbox.Item(id: "\(rid):allow", macID: "mac1", path: "/v1/requests/\(rid)/answer", createdAt: 2, expiresAt: 99))
    #expect(await outbox.claim(for: "mac1", by: "app", now: 3)?.id == "\(rid):allow")
}

@Test func anUnknownOutcomeIsNeverRetried() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    let unknown = json(ErrorBody(error: APIError(code: .outcomeUnknown, message: "This may or may not have reached the Mac.")))
    mac.respond { _ in .init(status: 409, body: unknown) }
    let (sync, _) = try await live(mac, outbox: outbox)
    let item = await sync.reply("s", RemoteReply(text: "go on"))
    try await until("unknown") { await sync.state.outcomes[item.id] == .unknown }
    // swiftlint:disable:next sleep_literal_in_tests -- proving the unknown outcome is not sent again
    try await Task.sleep(for: .milliseconds(100))
    #expect(mac.calls.count == 1)
    #expect(await outbox.items(for: "mac1").isEmpty)
    await sync.stop()
}

@Test func inProgressIsRetriedButAnUnmarkedServerErrorIsNot() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    let busy = json(ErrorBody(error: APIError(code: .inProgress, message: "Still running.", retryable: true)))
    let broken = json(ErrorBody(error: APIError(code: ErrorCode(rawValue: "internal"), message: "Broke.")))
    mac.respond { request in request.url!.path.hasSuffix("/reply") ? .init(status: 409, body: busy) : .init(status: 500, body: broken) }
    let (sync, _) = try await live(mac, outbox: outbox)
    let interrupt = await sync.interrupt("s")
    let reply = await sync.reply("s", RemoteReply(text: "go on"))
    try await until("dropped") { await sync.state.outcomes[interrupt.id] == .failed(APIError(code: ErrorCode(rawValue: "internal"), message: "Broke.")) }
    try await until("retried") { mac.calls.filter { $0.url!.path.hasSuffix("/reply") }.count >= 3 }
    #expect(await outbox.items(for: "mac1").map(\.id) == [reply.id])
    await sync.stop()
}

@Test func aRetryingItemHoldsBackOnlyItsOwnSession() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    let busy = json(ErrorBody(error: APIError(code: .inProgress, message: "Still running.", retryable: true)))
    mac.respond { request in request.url!.path.contains("/sessions/a/") ? .init(status: 409, body: busy) : .init(status: 200, body: try! Fixtures.data("InterruptResult.escape")) }
    let (sync, _) = try await live(mac, outbox: outbox)
    let first = await sync.reply("a", RemoteReply(text: "go on"))
    let second = await sync.interrupt("a")
    let other = await sync.interrupt("b")
    try await until("other session") { if case .delivered = await sync.state.outcomes[other.id] { true } else { false } }
    try await until("retried") { mac.calls.filter { $0.url!.path.contains("/sessions/a/") }.count >= 3 }
    #expect(mac.calls.allSatisfy { !$0.url!.path.hasSuffix("/sessions/a/interrupt") })
    #expect(await outbox.items(for: "mac1").map(\.id) == [first.id, second.id])
    await sync.stop()
}

@Test func aTappedRetrySendsANewKeyAndKeepsTheFirstAttempt() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    let unknown = json(ErrorBody(error: APIError(code: .outcomeUnknown, message: "This may or may not have reached the Mac.")))
    let resolved = json(ErrorBody(error: APIError(code: .alreadyResolved, message: "Already answered.")))
    mac.respond { request in
        let key = request.value(forHTTPHeaderField: "Idempotency-Key")
        return .init(status: 409, body: key == "\(rid):allow:r2" ? resolved : unknown)
    }
    let (sync, _) = try await live(mac, outbox: outbox)
    let first = await sync.answer(rid, .allow(confirmDestructive: false))
    try await until("unknown") { await sync.state.outcomes[first.id] == .unknown }
    #expect(await sync.retry(itemID: "nothing") == nil)

    let one = try #require(await sync.retry(itemID: first.id))
    #expect(one.id == "\(rid):allow:r1" && one.retryOf == first.id && one.retry == 1)
    #expect(one.path == first.path && one.body == first.body && one.expiresAt - one.createdAt == first.expiresAt - first.createdAt)
    try await until("r1 unknown") { await sync.state.outcomes[one.id] == .unknown }

    let two = try #require(await sync.retry(itemID: one.id))
    #expect(two.id == "\(rid):allow:r2" && two.retryOf == first.id)
    try await until("answered") { if case .answeredElsewhere = await sync.state.latestOutcome(of: first.id) { true } else { false } }
    let state = await sync.state
    #expect(state.outcomes[first.id] == .unknown && state.retries[first.id] == [one.id, two.id])
    #expect(await sync.retry(itemID: two.id) == nil)
    #expect(mac.calls.compactMap { $0.value(forHTTPHeaderField: "Idempotency-Key") } == [first.id, one.id, two.id])
    await sync.stop()
}

@Test func aRetriedItemMatchesTheSharedFixture() throws {
    let item = try JSONDecoder().decode(Outbox.Item.self, from: Fixtures.data("kit/OutboxItem.retry"))
    #expect(item.id == "\(rid):allow:r1" && item.retryOf == "\(rid):allow" && item.retry == 1 && item.answering == rid)
    let first = Outbox.Item(id: "\(rid):allow", macID: item.macID, path: item.path, body: item.body, createdAt: 1791560000, expiresAt: 1791646400)
    #expect(first.retried(1, now: item.createdAt) == item)
}

@Test func aTakeBackRightAfterANoteGoesAfterIt() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    let busy = json(ErrorBody(error: APIError(code: .inProgress, message: "Still running.", retryable: true)))
    let replies = Counter()
    mac.respond { request in
        if request.url!.path.hasSuffix("/reply") { return replies.next() < 2 ? .init(status: 409, body: busy) : .init(body: Data("{}".utf8)) }
        return .init(status: 204)
    }
    let (sync, _) = try await live(mac, outbox: outbox)
    let note = await sync.reply("s", RemoteReply(text: "also check the tests"))
    let back = await sync.takeBack(sessionID: "s")
    let again = await sync.takeBack(sessionID: "s")
    #expect(back.id.hasPrefix("s:takeback:") && back.id != again.id && back.method == "DELETE" && back.path == "/v1/sessions/s/mail")
    try await until("taken back") { if case .delivered = await sync.state.outcomes[again.id] { true } else { false } }
    #expect(mac.calls.map { "\($0.httpMethod!) \($0.url!.path)" } == ["POST /v1/sessions/s/reply", "POST /v1/sessions/s/reply", "POST /v1/sessions/s/reply",
                                                                       "DELETE /v1/sessions/s/mail", "DELETE /v1/sessions/s/mail"])
    #expect(mac.calls.last?.value(forHTTPHeaderField: "Idempotency-Key") == again.id)
    if case .delivered = await sync.state.outcomes[note.id] {} else { Issue.record("the note wasn't delivered") }
    await sync.stop()
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { defer { count += 1 }; return count } }
}

@Test func aSignedAnswerCarriesItsConfirmAndARefusedSignatureFailsOnlyThatAnswer() async throws {
    let mac = FakeMac()
    let (outbox, _) = try temporaryOutbox()
    let required = json(ErrorBody(error: APIError(code: .confirmRequired, message: "Confirm with Face ID.", details: ["level": "biometric"])))
    let unknown = json(ErrorBody(error: APIError(code: .outcomeUnknown, message: "This may or may not have reached the Mac.")))
    mac.respond { request in
        switch request.value(forHTTPHeaderField: "Idempotency-Key") {
        case "\(rid):allow": .init(status: 401, body: required)
        case "\(rid):deny": .init(status: 409, body: unknown)
        default: .init(body: Data("{}".utf8))
        }
    }
    let (sync, _) = try await live(mac, outbox: outbox)
    let allow = await sync.answer(rid, .allow(confirmDestructive: true), confirm: "v1.1791559200.c.AAAA")
    try await until("refused") { if case .failed(let error) = await sync.state.outcomes[allow.id] { error.code == .confirmRequired } else { false } }
    #expect(mac.calls.first?.value(forHTTPHeaderField: ConfirmSignature.header) == "v1.1791559200.c.AAAA")
    #expect(await sync.state.connection != .unpaired)

    let deny = await sync.answer(rid, .deny(message: nil), confirm: "v1.1791559200.u.BBBB")
    try await until("unknown") { await sync.state.outcomes[deny.id] == .unknown }
    let again = try #require(await sync.retry(itemID: deny.id, confirm: "v1.1791559300.u.CCCC"))
    try await until("retried") { await sync.state.outcomes[again.id] != nil }
    #expect(mac.calls.last?.value(forHTTPHeaderField: "Idempotency-Key") == again.id)
    #expect(mac.calls.last?.value(forHTTPHeaderField: ConfirmSignature.header) == "v1.1791559300.u.CCCC")
    await sync.stop()
}

private let latestAnswerRequestID = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"

@Test func aLaterAnswerReplacesOneStillWaiting() async throws {
    let (outbox, _) = try temporaryOutbox()
    let allow = Outbox.Item.answer(latestAnswerRequestID, .allow(confirmDestructive: false), macID: "mac1", now: 10)
    let elsewhere = Outbox.Item.answer("other", .allow(confirmDestructive: false), macID: "mac1", now: 11)
    let reply = Outbox.Item.reply("s", RemoteReply(text: "go on"), id: "reply", macID: "mac1", now: 12)
    for item in [allow, elsewhere, reply] { try await outbox.enqueue(item) }

    let deny = Outbox.Item.answer(latestAnswerRequestID, .deny(message: nil), macID: "mac1", now: 20)
    #expect(await outbox.withdrawOtherAnswers(like: deny, now: 20))
    try await outbox.enqueue(deny)

    #expect(await outbox.items(for: "mac1").map(\.id) == [elsewhere.id, reply.id, deny.id])
    var sent: [String] = []
    while let next = await outbox.claim(for: "mac1", by: "app", now: 21) {
        sent.append(next.id)
        await outbox.remove(next.id)
    }
    #expect(sent.contains(deny.id) && !sent.contains(allow.id))
}

@Test func theSameAnswerAgainIsAReplayNotAReplacement() async throws {
    let (outbox, _) = try temporaryOutbox()
    let allow = Outbox.Item.answer(latestAnswerRequestID, .allow(confirmDestructive: false), macID: "mac1", now: 10)
    try await outbox.enqueue(allow)
    #expect(await outbox.withdrawOtherAnswers(like: allow, now: 20))
    #expect(await outbox.items(for: "mac1") == [allow])
}

@Test func anAnswerBeingSentIsNotWithdrawn() async throws {
    let (outbox, _) = try temporaryOutbox()
    let allow = Outbox.Item.answer(latestAnswerRequestID, .allow(confirmDestructive: false), macID: "mac1", now: 10)
    try await outbox.enqueue(allow)
    #expect(await outbox.claim(for: "mac1", by: "app", now: 10)?.id == allow.id)

    let deny = Outbox.Item.answer(latestAnswerRequestID, .deny(message: nil), macID: "mac1", now: 11)
    #expect(await outbox.withdrawOtherAnswers(like: deny, now: 11) == false)
    #expect(await outbox.items(for: "mac1") == [allow])

    // A claim whose process died lapses, and then it can go.
    #expect(await outbox.withdrawOtherAnswers(like: deny, now: 10 + Outbox.claimLifetime + 1))
    #expect(await outbox.items(for: "mac1").isEmpty)
}

private final class HeldWriteLock: @unchecked Sendable {
    private var db: OpaquePointer?
    init(_ file: URL) {
        precondition(sqlite3_open(file.path, &db) == SQLITE_OK)
        precondition(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
    }
    func release() {
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        sqlite3_close(db)
        db = nil
    }
}

private func shortTimeoutOutbox() throws -> (Outbox, URL) {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString).sqlite")
    return (try Outbox(file: file, busyTimeout: 50), file)
}

@Test func anEnqueueTheDatabaseRefusesThrowsAndLeavesNothingQueued() async throws {
    let (outbox, file) = try shortTimeoutOutbox()
    let lock = HeldWriteLock(file)
    let item = Outbox.Item(id: "a", macID: "mac1", path: "/v1/sessions/s/reply", createdAt: 1, expiresAt: 99)
    await #expect(throws: Outbox.Failure.self) { try await outbox.enqueue(item) }
    lock.release()
    #expect(await outbox.items(for: "mac1").isEmpty)
    try await outbox.enqueue(item)
    #expect(await outbox.items(for: "mac1") == [item])
}

@Test func aReplyThatNeverReachedTheQueueSettlesAsNotSentAndRetries() async throws {
    let mac = FakeMac()
    let (outbox, file) = try shortTimeoutOutbox()
    mac.respond { _ in .init(body: Data("{}".utf8)) }
    let sync = try engine(mac, outbox: outbox)
    await sync.start()
    let socket = try await mac.socket(0)
    try socket.push(fixture: "ServerEvent.welcome")
    try socket.push(fixture: "ServerEvent.snapshot")
    try await until("snapshot") { await sync.state.seq == 41 }

    let lock = HeldWriteLock(file)
    let item = await sync.reply("s", RemoteReply(text: "go on"))
    let state = await sync.state
    #expect(state.outcomes[item.id] == .notDelivered)
    #expect(state.pending.isEmpty)
    #expect(mac.calls.isEmpty)
    lock.release()

    let again = try #require(await sync.retry(itemID: item.id))
    try await until("delivered") { if case .delivered = await sync.state.outcomes[again.id] { true } else { false } }
    #expect(again.id != item.id && mac.calls.compactMap { $0.value(forHTTPHeaderField: "Idempotency-Key") } == [item.id])
    await sync.stop()
}

@Test func evictingAnOutcomeAlsoForgetsItsRetriesAndSettledItem() async throws {
    let sync = try engine(FakeMac())
    let first = Outbox.Item.reply("s", RemoteReply(text: "hello"), id: "original", macID: endpoint.macID, now: 0)
    await sync.rememberForEvictionTest(first)
    let retry = try #require(await sync.retry(itemID: first.id))
    #expect(await sync.state.retries[first.id] == [retry.id])
    for index in 0..<50 {
        await sync.record("settled-\(index)", .delivered(Data()))
    }
    #expect(await sync.state.outcomes.count == 50)
    #expect(await sync.state.outcomes[first.id] == nil)
    #expect(await sync.state.retries[first.id] == nil)
    #expect(await sync.hasSettledForEvictionTest(first.id) == false)
    #expect(await sync.retry(itemID: first.id) == nil)
    await sync.stop()
}

private extension SyncEngine {
    func rememberForEvictionTest(_ item: Outbox.Item) {
        settled[item.id] = item
        record(item.id, .unknown)
    }
    func hasSettledForEvictionTest(_ id: String) -> Bool { settled[id] != nil }
}
