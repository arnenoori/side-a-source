import Foundation
@testable import SideARemoteKit
import SideAProtocol
import Testing

private func message(_ seq: Int, _ text: String = "m") -> TranscriptMessage {
    TranscriptMessage(seq: seq, uuid: "u\(seq)", role: .assistant, text: "\(text)\(seq)")
}

private func cursor(_ generation: String, _ seq: Int, _ rev: Int) -> Cursor { Cursor("\(generation).\(seq).\(rev)") }

private func page(_ seqs: ClosedRange<Int>?, generation: String = "g1", more: Bool = false, replaced: [TranscriptMessage] = [],
                  reset: Bool = false, rev: Int? = nil) -> TranscriptPage {
    let messages = seqs.map { $0.map { message($0) } } ?? []
    let end = seqs?.upperBound ?? 0
    return TranscriptPage(sessionID: "s", generation: generation, messages: messages, replaced: replaced,
                          before: (seqs?.lowerBound ?? 0) > 0 ? cursor(generation, seqs!.lowerBound, 0) : nil,
                          after: cursor(generation, end, rev ?? end), hasMoreAfter: more, count: end + 1, reset: reset)
}

private func delta(_ messages: [TranscriptMessage], generation: String = "g1", rev: Int) -> TranscriptDelta {
    TranscriptDelta(sessionID: "s", generation: generation, messages: messages, cursor: cursor(generation, messages.last?.seq ?? 0, rev))
}

private actor Pages {
    var queue: [Result<TranscriptPage, Error>]
    var asked: [RemoteClient.Page] = []
    var subscribed: [Cursor?] = []
    init(_ queue: [Result<TranscriptPage, Error>]) { self.queue = queue }
    func next(_ query: RemoteClient.Page) throws -> TranscriptPage {
        asked.append(query)
        return try queue.removeFirst().get()
    }
    func subscribe(_ cursor: Cursor?) { subscribed.append(cursor) }
    func add(_ more: [Result<TranscriptPage, Error>]) { queue += more }
}

private func feed(_ pages: Pages) -> TranscriptFeed {
    TranscriptFeed(sessionID: "s", reloadWait: .milliseconds(5), opening: 0, fetch: { try await pages.next($0) }, subscribe: { _, cursor in await pages.subscribe(cursor) }, unsubscribe: { _ in })
}

private func seqs(_ feed: TranscriptFeed) async -> [Int] { await feed.window.messages.map(\.seq) }

@Test func aDeltaAfterAGapIsRepairedFromAfterPagesWithoutDuplicates() async throws {
    let pages = Pages([.success(page(5...9))])
    let feed = feed(pages)
    try await feed.loadLatest()
    #expect(await seqs(feed) == Array(5...9))
    #expect(await pages.subscribed == [cursor("g1", 9, 9)])

    await feed.receive(.transcriptAppend(delta([message(10), message(11)], rev: 100)))
    #expect(await seqs(feed) == Array(5...11))
    #expect(await feed.cursor == cursor("g1", 11, 100))
    await pages.add([.success(page(10...13, more: true, replaced: [message(7, "grown")], rev: 104)), .success(page(14...15, rev: 106))])
    await feed.receive(.transcriptAppend(delta([message(15), message(16)], rev: 107)))
    #expect(await feed.window.repairing)
    await feed.receive(.transcriptAppend(delta([message(17)], rev: 108)))
    await feed.settled()
    let window = await feed.window
    #expect(window.messages.map(\.seq) == Array(5...17) && !window.repairing)
    #expect(window.messages[2].text == "grown7")
    #expect(await pages.asked == [.latest, .after(cursor("g1", 11, 100)), .after(cursor("g1", 13, 104))])
    #expect(await feed.cursor == cursor("g1", 17, 108))
}

@Test func replaceChangesOnlyHeldMessages() async throws {
    let pages = Pages([.success(page(0...3))])
    let feed = feed(pages)
    try await feed.loadLatest()
    await feed.receive(.transcriptReplace(delta([message(2, "new"), message(9, "new")], rev: 50)))
    let window = await feed.window
    #expect(window.messages.map(\.text) == ["m0", "m1", "new2", "m3"] && !window.hasEarlier)
    #expect(await feed.cursor == cursor("g1", 9, 50))
}

@Test func resetAndAStaleCursorStartTheWindowAgain() async throws {
    let pages = Pages([.success(page(5...9)), .success(page(0...2, generation: "g2"))])
    let feed = feed(pages)
    try await feed.loadLatest()
    #expect(await feed.window.hasEarlier)
    await feed.receive(.transcriptReset(sessionID: "s", generation: "g2"))
    #expect(await feed.window.generation == "g2")
    #expect(await seqs(feed) == [0, 1, 2])

    await pages.add([.success(page(0...3, generation: "g3"))])
    await feed.receive(.transcriptAppend(delta([message(3)], generation: "g3", rev: 3)))
    #expect(await feed.window.generation == "g3")

    await pages.add([.success(page(0...6, generation: "g4", reset: true)), .success(page(0...6, generation: "g4"))])
    await feed.receive(.transcriptAppend(delta([message(9)], generation: "g3", rev: 9)))
    await feed.settled()
    let window = await feed.window
    #expect(window.generation == "g4" && window.messages.count == 7 && !window.repairing)
    #expect(await pages.subscribed == [cursor("g1", 9, 9), cursor("g2", 2, 2), cursor("g3", 3, 3), cursor("g4", 6, 6)])
}

@Test func aResetWhosePageFailsKeepsTheOldWindowAndLoadsAgainUntilItArrives() async throws {
    let pages = Pages([.success(page(5...9)), .failure(URLError(.notConnectedToInternet)), .failure(URLError(.timedOut)),
                       .success(page(0...3, generation: "g2"))])
    let feed = feed(pages)
    try await feed.loadLatest()
    await feed.receive(.transcriptReset(sessionID: "s", generation: "g2"))
    #expect(await seqs(feed) == Array(5...9))
    await feed.receive(.transcriptAppend(delta([message(10)], rev: 10)))
    #expect(await seqs(feed) == Array(5...9))
    try await until("the page") { await feed.window.generation == "g2" }
    #expect(await seqs(feed) == [0, 1, 2, 3])
    #expect(await pages.subscribed.last == cursor("g2", 3, 3))
    await feed.receive(.transcriptAppend(delta([message(4)], generation: "g2", rev: 4)))
    #expect(await seqs(feed) == [0, 1, 2, 3, 4])
}

// As the app makes a feed: it opens with the user's last prompts, which a Mac with `transcript.context` sends above the page.

private func shippingFeed(_ pages: Pages) -> TranscriptFeed {
    TranscriptFeed(sessionID: "s", reloadWait: .milliseconds(5), fetch: { try await pages.next($0) }, subscribe: { _, cursor in await pages.subscribe(cursor) },
                   unsubscribe: { _ in })
}

private func opening(_ seqs: ClosedRange<Int>, prompts: [Int]) -> TranscriptPage {
    var page = page(seqs)
    page.context = prompts.map { TranscriptMessage(seq: $0, uuid: "u\($0)", role: .user, text: "prompt \($0)") }
    return page
}

@Test func aRepairAroundTheOpeningContextKeepsItAndItsGaps() async throws {
    let pages = Pages([.success(opening(300...309, prompts: [120, 290]))])
    let feed = shippingFeed(pages)
    try await feed.loadLatest()
    await feed.settled()
    #expect(await seqs(feed) == [120, 290] + Array(300...309))

    await feed.receive(.transcriptAppend(delta([message(310)], rev: 310)))
    await pages.add([.success(page(311...313, more: true, replaced: [message(290, "edited"), message(305, "grown")], rev: 313)),
                     .success(page(314...314, rev: 314))])
    await feed.receive(.transcriptAppend(delta([message(314), message(315)], rev: 315)))
    #expect(await feed.window.repairing)
    await feed.receive(.transcriptAppend(delta([message(316)], rev: 316)))
    await feed.settled()
    let window = await feed.window
    #expect(window.messages.map(\.seq) == [120, 290] + Array(300...316) && !window.repairing)
    #expect(window.messages[1].text == "edited290" && window.messages[7].text == "grown305", "a context row and a page row both took the change")
    #expect(window.before == cursor("g1", 300, 0) && window.hasEarlier)
    #expect(await pages.asked == [.opening(prompts: 2), .after(cursor("g1", 310, 310)), .after(cursor("g1", 313, 313))])
    #expect(await feed.cursor == cursor("g1", 316, 316))

    await pages.add([.success(page(280...299))])
    try await feed.loadSteps(through: 291)
    #expect(await seqs(feed) == [120] + Array(280...316), "the steps between the prompts still page in from where they stood")
}

@Test func loadEarlierPrependsTheOlderPage() async throws {
    let pages = Pages([.success(page(5...9)), .success(page(0...4))])
    let feed = feed(pages)
    try await feed.loadLatest()
    try await feed.loadEarlier()
    let window = await feed.window
    #expect(window.messages.map(\.seq) == Array(0...9) && !window.hasEarlier)
    #expect(await pages.asked.last == .before(cursor("g1", 5, 0)))
}

/// The delta that found the gap held the newest rows: a repair whose pages fail is asked for again until they come, since
/// no other delta may arrive to start one.
@Test func aRepairWhosePagesFailIsAskedAgainUntilTheNewestRowsArrive() async throws {
    let pages = Pages([.success(page(5...9))])
    let feed = feed(pages)
    try await feed.loadLatest()
    await pages.add([.failure(URLError(.notConnectedToInternet)), .failure(URLError(.timedOut)), .success(page(10...12))])
    await feed.receive(.transcriptAppend(delta([message(12)], rev: 12)))
    try await until("the newest rows") { await feed.window.messages.last?.seq == 12 }
    await feed.settled()
    #expect(await seqs(feed) == Array(5...12))
    #expect(await !feed.window.repairing)
    #expect(await Array(pages.asked.dropFirst()) == [RemoteClient.Page](repeating: .after(cursor("g1", 9, 9)), count: 3))
}

private actor PageGate {
    private(set) var waiting = false
    private var opened = false
    func pass() async {
        waiting = true
        while !opened { try? await Task.sleep(for: .milliseconds(2)) }
    }
    func open() { opened = true }
}

/// A screen that leaves while its page loads closes the feed and its subscription: the page arriving after doesn't
/// subscribe the session again, which would have the Mac stream to a feed nobody holds.
@Test func aFeedClosedWhileItsPageLoadsDoesNotSubscribeAgain() async throws {
    for held in [false, true] {
        let pages = Pages([.success(page(5...9)), .success(page(10...11))])
        let gate = PageGate()
        let feed = TranscriptFeed(sessionID: "s", reloadWait: .milliseconds(5), opening: 0, fetch: { query in
            await gate.pass()
            return try await pages.next(query)
        }, subscribe: { _, cursor in await pages.subscribe(cursor) }, unsubscribe: { _ in })
        if held { await feed.seed(TranscriptWindow(generation: "g1", messages: (5...9).map { message($0) }, after: cursor("g1", 9, 9))) }
        let loading = Task { try await feed.loadLatest() }
        try await until("the page asked for") { await gate.waiting }
        await feed.close()
        await gate.open()
        try await loading.value
        #expect(await pages.subscribed.isEmpty, "rows held before: \(held)")
    }
}
