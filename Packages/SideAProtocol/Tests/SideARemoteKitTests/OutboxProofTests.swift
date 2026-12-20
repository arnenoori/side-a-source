import Foundation
import SideAProtocol
@testable import SideARemoteKit
import Testing

private struct ClaimModel {
    struct Lease { let worker: String; let at: Timestamp }
    var rows: [String: Outbox.Item] = [:]
    var leases: [String: Lease] = [:]
    var now: Timestamp = 100

    mutating func claim(mac: String, worker: String, skipping: Set<String>) -> Outbox.Item? {
        let ordered = rows.values.filter { $0.macID == mac }.sorted { $0.createdAt < $1.createdAt }
        var targets: Set<String> = []
        let heads = ordered.filter { targets.insert($0.target).inserted }.filter { row in
            guard !skipping.contains(row.target) else { return false }
            guard let lease = leases[row.id] else { return true }
            return lease.worker == worker || now > lease.at + Outbox.claimLifetime
        }
        let choice = heads.first { $0.answering != nil } ?? heads.first
        if let choice { leases[choice.id] = Lease(worker: worker, at: now) }
        return choice
    }

    mutating func remove(_ id: String) {
        rows[id] = nil
        leases[id] = nil
    }
}

@Test(arguments: [UInt64(13), 93, 727])
func outboxWorkersStayInLockstepAcrossRestartAndForget(seed: UInt64) async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let file = dir.appendingPathComponent("outbox.sqlite")
    var workers = [try Outbox(file: file), try Outbox(file: file)]
    var rng = ProofRandom(state: seed)
    var model = ClaimModel()
    for step in 1...350 {
        let worker = rng.next(2)
        let mac = rng.next(2) == 0 ? "you" : "alex"
        var existing = model.rows.keys.sorted()
        let id = existing.isEmpty ? "none" : existing.remove(at: rng.next(existing.count))
        switch rng.next(10) {
        case 0...2:
            let paths = ["/v1/sessions/a/reply", "/v1/sessions/b/reply", "/v1/requests/you/answer"]
            let item = Outbox.Item(id: "r\(step)", macID: mac, path: paths[rng.next(paths.count)], createdAt: Double(step), expiresAt: 9999)
            model.rows[item.id] = item
            try await workers[worker].enqueue(item)
        case 3...5:
            let skip: Set<String> = rng.next(2) == 0 ? [] : ["session:a"]
            let expected = model.claim(mac: mac, worker: "w\(worker)", skipping: skip)
            let actual = await workers[worker].claim(for: mac, by: "w\(worker)", now: model.now, skipping: skip)
            #expect(actual == expected, "seed \(seed), step \(step)")
        case 6: await workers[worker].release(id); model.leases[id] = nil
        case 7: await workers[worker].remove(id); model.remove(id)
        case 8:
            model.now += [1, Outbox.claimLifetime, Outbox.claimLifetime + 1][rng.next(3)]
            workers[worker] = try Outbox(file: file)
        default:
            await workers[worker].forget(mac: mac)
            for id in model.rows.values.filter({ $0.macID == mac }).map(\.id) { model.remove(id) }
        }
        for id in ["you", "alex"] {
            let expected = model.rows.values.filter { $0.macID == id }.sorted { $0.createdAt < $1.createdAt }
            #expect(await workers[1-worker].items(for: id) == expected)
        }
    }
}

private actor MutationReplies {
    var calls: [String] = []
    let statuses: [Int]
    init(_ statuses: [Int]) { self.statuses = statuses }

    func send(_ request: URLRequest) throws -> (Int, Data) {
        calls.append(request.value(forHTTPHeaderField: "Idempotency-Key") ?? "")
        let status = calls.count <= statuses.count ? statuses[calls.count - 1] : 200
        switch status {
        case 409: return (status, Data(#"{"error":{"code":"outcome_unknown","message":"unknown","retryable":false}}"#.utf8))
        case 503: throw URLError(.networkConnectionLost)
        default: return (status, Data())
        }
    }
}

@Test(arguments: [200, 401, 409])
func outboxFlapKeepsTheKeyAndSettledUnknownNeverPostsAgain(status: Int) async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let outbox = try Outbox(file: dir.appendingPathComponent("outbox.sqlite"))
    let replies = MutationReplies([503, status])
    let transport = ProofTransport { try await replies.send($0) }
    let engine = try proofEngine(transport, outbox: outbox)
    let item = Outbox.Item.reply("you", RemoteReply(text: "Check"), id: "first", macID: "you", now: 99)
    try await outbox.enqueue(item)
    await engine.set(.live(since: 100))
    await engine.markCaughtUpForTest()
    await engine.drain()
    #expect(await replies.calls == ["first"])
    #expect(await outbox.items(for: "you").first?.attempts == 1)
    await engine.drain()
    await engine.drain()
    #expect(await replies.calls == ["first", "first"])
    #expect(await outbox.items(for: "you").isEmpty == (status != 401))
    if status == 401 { #expect(await engine.stored.connection == .unpaired) }
    if status == 409 { #expect(await engine.stored.latestOutcome(of: "first") == .unknown) }
    await engine.stop()
}


@Test func independentSQLiteHandlesCannotBothClaimTheSameRow() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let file = dir.appendingPathComponent("outbox.sqlite")
    let left = try Outbox(file: file)
    let right = try Outbox(file: file)
    let row = Outbox.Item.reply("you", RemoteReply(text: "Check"), id: "one", macID: "you", now: 100)
    try await left.enqueue(row)
    async let a = left.claim(for: "you", by: "you", now: 100)
    async let b = right.claim(for: "you", by: "alex", now: 100)
    let claims = await [a, b].compactMap { $0 }
    #expect(claims == [row])
}
