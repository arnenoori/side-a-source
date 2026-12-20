import SideAProtocol
@testable import SideARemoteKit
import Testing

private func proofRow(_ seq: Int, generation: String, text: String = "you") -> TranscriptMessage {
    TranscriptMessage(seq: seq, uuid: "\(generation)-\(seq)", role: .assistant, text: text)
}

private actor TranscriptPages {
    var generation = "g0"
    var reads = 0

    func change(_ value: String) { generation = value }

    func fetch(_ page: RemoteClient.Page) throws -> TranscriptPage {
        reads += 1
        let low: Int
        switch page {
        case .before(let cursor):
            low = try #require(Int(cursor.raw)) - 2
        default:
            low = 12
        }
        return TranscriptPage(sessionID: "you", generation: generation,
                              messages: (low...(low + 1)).map { proofRow($0, generation: generation) },
                              before: low > 0 ? Cursor(String(low)) : nil, after: Cursor("\(generation)-\(low+1)"), count: 14)
    }
}

@Test(arguments: [UInt64(5), 71, 913])
func transcriptModelChecksOverlapsReplacementsAndGenerationChanges(seed: UInt64) async throws {
    let server = TranscriptPages()
    let feed = TranscriptFeed(sessionID: "you", opening: 0, fetch: { try await server.fetch($0) }, subscribe: { _, _ in }, unsubscribe: { _ in })
    try await feed.loadLatest()
    var rng = ProofRandom(state: seed)
    var generation = "g0"
    var last = 13
    var model = [12: "you", 13: "you"]
    for step in 1...150 {
        let operation = rng.next(6)
        let cursor = Cursor("cursor-\(step)")
        if operation == 0 {
            generation = "g\(step)"
            await server.change(generation)
            await feed.receive(.transcriptReset(sessionID: "you", generation: generation))
            model = [12: "you", 13: "you"]
            last = 13
        } else if operation <= 3 {
            let offset = rng.next(3) - 1
            let rows = (last + offset...last + offset + 2).map { proofRow($0, generation: generation) }
            await feed.receive(.transcriptAppend(TranscriptDelta(sessionID: "you", generation: generation, messages: rows, cursor: cursor)))
            for row in rows { model[row.seq] = "you" }
            last += offset + 2
        } else {
            let seq = 11 + rng.next(last - 9)
            let gen = operation == 4 ? generation : "old"
            let row = proofRow(seq, generation: gen, text: "alex")
            await feed.receive(.transcriptReplace(TranscriptDelta(sessionID: "you", generation: gen, messages: [row], cursor: cursor)))
            if gen == generation && model[seq] != nil { model[seq] = "alex" }
        }
        let window = await feed.window
        #expect(window.generation == generation)
        #expect(window.messages.map(\.seq) == model.keys.sorted(), "seed \(seed), step \(step)")
        #expect(window.messages.map(\.text) == model.keys.sorted().map { model[$0] })
    }
    var events = await feed.windows().makeAsyncIterator()
    let held = await feed.window
    await feed.close()
    let reads = await server.reads
    await feed.receive(.transcriptReset(sessionID: "you", generation: "closed"))
    #expect(await events.next() == nil)
    #expect(await feed.window == held)
    #expect(await server.reads == reads)
}

@Test func openingMakesOneInitialFetchAndAtMostThreeBackfills() async throws {
    let server = TranscriptPages()
    let feed = TranscriptFeed(sessionID: "you", fetch: { try await server.fetch($0) }, subscribe: { _, _ in }, unsubscribe: { _ in })
    try await feed.loadLatest()
    await feed.settled()
    #expect(await server.reads == 4)
    #expect(await feed.window.messages.map(\.seq) == Array(6...13))
    await feed.close()
}

