import Foundation
@testable import SideARemoteKit
import SideAProtocol
import Testing
import SideAProtocolFixtures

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

/// Pages that come when the test answers them, by the order they were asked in.
private actor HeldPages {
    private(set) var asked: [RemoteClient.Page] = []
    private var answers: [Int: TranscriptPage] = [:]
    private var waiting: [Int: CheckedContinuation<TranscriptPage, Never>] = [:]

    func next(_ query: RemoteClient.Page) async -> TranscriptPage {
        let index = asked.count
        asked.append(query)
        if let page = answers.removeValue(forKey: index) { return page }
        return await withCheckedContinuation { waiting[index] = $0 }
    }

    func answer(_ index: Int, _ page: TranscriptPage) {
        if let waiter = waiting.removeValue(forKey: index) { waiter.resume(returning: page) } else { answers[index] = page }
    }
}

/// A search reaching back for its match asks for earlier rows again before the last ask has come back, so two can go out
/// from the same rows. The one that comes back last answers a place the window has already paged past, and must not
/// take it back there: the window would say it has earlier rows when it holds the first.
@Test func anEarlierPageForRowsAlreadyPagedPastIsDropped() async throws {
    let pages = HeldPages()
    await pages.answer(0, page(50...99))
    let feed = TranscriptFeed(sessionID: "s", reloadWait: .milliseconds(5), opening: 0, fetch: { await pages.next($0) },
                              subscribe: { _, _ in }, unsubscribe: { _ in })
    try await feed.loadLatest()
    let first = Task { try await feed.loadEarlier() }
    try await until("the first ask") { await pages.asked.count == 2 }
    let again = Task { try await feed.loadEarlier() }
    try await until("the same ask again") { await pages.asked.count == 3 }
    await pages.answer(1, page(20...49))
    try await first.value
    let next = Task { try await feed.loadEarlier() }
    try await until("the page before that") { await pages.asked.count == 4 }
    await pages.answer(3, page(0...19))
    try await next.value
    await pages.answer(2, page(20...49))
    try await again.value
    let window = await feed.window
    #expect(window.messages.map(\.seq) == Array(0...99))
    #expect(!window.hasEarlier, "the first row is held: nothing earlier to offer")
    #expect(await pages.asked == [.latest, .before(cursor("g1", 50, 0)), .before(cursor("g1", 50, 0)), .before(cursor("g1", 20, 0))])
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

@Test func returningToAScrolledTranscriptKeepsItsRowsAndResumeCursor() async throws {
    let mac = FakeMac()
    let rows = (0..<80).map { TranscriptMessage(seq: $0, uuid: "m\($0)", role: .assistant, at: 0, text: "Message") }
    let saved = TranscriptWindow(generation: "generation", messages: rows, hasEarlier: true, before: Cursor("before"), after: Cursor("after"))
    let sync = try engine(mac)
    let first = await sync.watch("session")
    await first.seed(saved)
    await sync.unwatch("session")
    let other = await sync.watch("other")
    await other.seed(saved)
    await sync.unwatch("other")
    let returned = await sync.watch("session")
    #expect(await returned.window == saved)
    #expect(await returned.cursor == Cursor("after"))
    await sync.unwatch("session")
    await sync.stop()
}

private let sid = "8c1d2f3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f"

@Test(arguments: [false, true])
func theOpeningPageAsksForContextOnlyOfAMacThatGivesIt(_ gives: Bool) async throws {
    let mac = FakeMac()
    var said = hello
    if gives { said.capabilities.insert(.transcriptContext) }
    mac.hello(.init(body: json(said)))
    let body = try Fixtures.data("TranscriptPage.context")
    mac.respond { request in request.url?.path.hasSuffix("/transcript") == true ? .init(body: body) : .init(status: 404) }
    let sync = try engine(mac)
    await sync.start()
    let socket = try await mac.socket(0)
    socket.push(nil, .welcome(Welcome(epoch: "e5b0c7d2a1f3", seq: 41, replay: false, snapshotOverREST: false, hello: said)))
    try await until("live") { await sync.state.connection.isLive }
    let feed = await sync.transcript(sid)
    try await feed.loadLatest()
    let opened = try #require(mac.calls.first { $0.url?.path.hasSuffix("/transcript") == true }?.url)
    let query = URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(query == (gives ? [URLQueryItem(name: "context", value: "2")] : []))
    #expect(await feed.window.messages.map(\.seq) == [120, 161, 162, 163, 301, 448])
    await sync.stop()
}

private func snapshotEvent(epoch: String, seq: Int) throws -> ServerEvent {
    var event = try #require(JSONSerialization.jsonObject(with: Fixtures.data("ServerEvent.snapshot")) as? [String: Any])
    var data = try #require(event["data"] as? [String: Any])
    data["epoch"] = epoch
    data["seq"] = seq
    event["data"] = data
    return try JSONDecoder().decode(ServerEvent.self, from: JSONSerialization.data(withJSONObject: event))
}

@Test func aSliceAnsweredAfterANewEpochsSnapshotIsLeftOut() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let first = try await mac.socket(0)
    try first.push(fixture: "ServerEvent.welcome")
    try first.push(fixture: "ServerEvent.snapshot")
    try await until("snapshot") { await sync.state.seq == 41 }

    let paths = ["/v1/requests", "/v1/accounts"]
    let gates = paths.map { mac.hold($0) }
    let old: [String: Data] = ["/v1/requests": json(RequestList(requests: [], seq: 60)),
                               "/v1/accounts": json(AccountList(accounts: [], seq: 60))]
    mac.respond { request in old[request.url?.path ?? ""].map { .init(body: $0) } ?? .init(status: 404) }
    let refreshes = [Task { try await sync.refreshRequests() }, Task { try await sync.refreshAccounts() }]
    try await until("all asked") { gates.allSatisfy { $0.arrived == 1 } }

    first.serverClose(1001)
    let second = try await mac.socket(1)
    second.push(nil, welcome("f00d", seq: 2, replay: false))
    second.push(nil, try snapshotEvent(epoch: "f00d", seq: 2))
    try await until("new epoch") { await sync.state.epoch == "f00d" }
    let before = await sync.state
    #expect(before.accounts.count == 1 && before.requests.count == 1)

    for gate in gates { gate.open() }
    for refresh in refreshes { try await refresh.value }
    let after = await sync.state
    #expect(after.requests == before.requests && after.accounts == before.accounts)
    #expect(after.sliceSeq.isEmpty && after.seq == 2)
    await sync.stop()
}

@Test func aSliceAnsweredInTheSameEpochStillRefreshes() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let socket = try await mac.socket(0)
    try socket.push(fixture: "ServerEvent.welcome")
    try socket.push(fixture: "ServerEvent.snapshot")
    try await until("snapshot") { await sync.state.seq == 41 }
    let gate = mac.hold("/v1/requests")
    let list = json(RequestList(requests: [], seq: 60))
    mac.respond { _ in .init(body: list) }
    let refresh = Task { try await sync.refreshRequests() }
    try await until("asked") { gate.arrived == 1 }
    gate.open()
    try await refresh.value
    let state = await sync.state
    #expect(state.requests.isEmpty && state.sliceSeq[.requests] == 60 && state.seq == 41)
    await sync.stop()
}
