import Foundation
@testable import SideARemoteKit
import SideAProtocol
import Testing

// The newest page of a long turn is all steps, and the phone folds a turn's steps behind one line: opened on that page
// alone, a session showed "346 earlier messages", "Working for 2m" and its latest step. An opened window asks the Mac for the
// user's last two messages with the page (`transcript.context`), and reaches back for them itself from a Mac that sends none.

private func row(_ seq: Int, prompt: Bool) -> TranscriptMessage {
    prompt ? TranscriptMessage(seq: seq, uuid: "u\(seq)", role: .user, text: "prompt \(seq)")
        : TranscriptMessage(seq: seq, uuid: "u\(seq)", role: .tools, tools: [TranscriptTool(id: "t\(seq)", name: "Bash", summary: "Bash: make", status: .ok)])
}

private func cursor(_ seq: Int) -> Cursor { Cursor("g1.\(seq).0") }

/// Rows `seqs` as the Mac pages them, the ones in `prompts` the user's and the rest steps.
private func page(_ seqs: ClosedRange<Int>, prompts: Set<Int> = []) -> TranscriptPage {
    TranscriptPage(sessionID: "s", generation: "g1", messages: seqs.map { row($0, prompt: prompts.contains($0)) },
                   before: seqs.lowerBound > 0 ? cursor(seqs.lowerBound) : nil, after: Cursor("g1.\(seqs.upperBound).\(seqs.upperBound)"),
                   count: seqs.upperBound + 1)
}

private struct Offline: Error {}

private actor Pages {
    var queue: [Result<TranscriptPage, Error>]
    var asked: [RemoteClient.Page] = []
    /// Holds the first earlier page until `open()`.
    private var gated: Bool
    private var gate: CheckedContinuation<Void, Never>?
    init(_ queue: [Result<TranscriptPage, Error>], gated: Bool = false) { self.queue = queue; self.gated = gated }
    func next(_ query: RemoteClient.Page) async throws -> TranscriptPage {
        asked.append(query)
        if case .before = query, gated { await withCheckedContinuation { gate = $0 } }
        guard !queue.isEmpty else { throw Offline() }
        return try queue.removeFirst().get()
    }
    func open() {
        gated = false
        gate?.resume()
        gate = nil
    }
}

private actor Seen {
    var windows: [[Int]] = []
    func add(_ window: TranscriptWindow) { windows.append(window.messages.map(\.seq)) }
}

private func feed(_ pages: Pages) -> TranscriptFeed {
    TranscriptFeed(sessionID: "s", reloadWait: .milliseconds(5), fetch: { try await pages.next($0) }, subscribe: { _, _ in }, unsubscribe: { _ in })
}

private func seqs(_ feed: TranscriptFeed) async -> [Int] { await feed.window.messages.map(\.seq) }

@Test func anOpenedLongTurnReachesBackForTheLastTwoPromptsAndShowsThemInOneGo() async throws {
    let pages = Pages([.success(page(300...349)), .success(page(250...299, prompts: [280])), .success(page(200...249, prompts: [230]))], gated: true)
    let feed = feed(pages)
    let seen = Seen()
    let windows = await feed.windows()
    let watching = Task { for await window in windows { await seen.add(window) } }
    try await feed.loadLatest()
    try await until("the newest page shown") { await seen.windows == [Array(300...349)] }
    await pages.open()
    await feed.settled()
    #expect(await seqs(feed) == Array(200...349))
    #expect(await pages.asked == [.opening(prompts: 2), .before(cursor(300)), .before(cursor(250))])
    let window = await feed.window
    #expect(window.hasEarlier && window.before == cursor(200), "the pill above them still loads the rest")
    try await until("both windows") { await seen.windows.count == 2 }
    #expect(await seen.windows == [Array(300...349), Array(200...349)],
            "the newest page shows at once, then the earlier rows join above it in one change, the rows on screen untouched")
    watching.cancel()
}

@Test func aWindowThatAlreadyHoldsTwoPromptsAsksForNothingMore() async throws {
    let pages = Pages([.success(page(10...30, prompts: [12, 25]))])
    let feed = feed(pages)
    try await feed.loadLatest()
    await feed.settled()
    #expect(await pages.asked == [.opening(prompts: 2)])
    #expect(await seqs(feed) == Array(10...30))
}

@Test func reachingBackStopsAtTheConversationsStart() async throws {
    let pages = Pages([.success(page(5...9)), .success(page(0...4, prompts: [0]))])
    let feed = feed(pages)
    try await feed.loadLatest()
    await feed.settled()
    #expect(await seqs(feed) == Array(0...9))
    #expect(await pages.asked == [.opening(prompts: 2), .before(cursor(5))])
    #expect(await !feed.window.hasEarlier)
}

@Test func reachingBackTakesThreePagesAtMost() async throws {
    let pages = Pages([.success(page(400...449)), .success(page(350...399)), .success(page(300...349)), .success(page(250...299)),
                       .success(page(200...249, prompts: [210, 220]))])
    let feed = feed(pages)
    try await feed.loadLatest()
    await feed.settled()
    #expect(await pages.asked.count == 1 + TranscriptFeed.openingPages)
    #expect(await seqs(feed) == Array(250...449))
    #expect(await feed.window.hasEarlier)
}

@Test func aFailedEarlierPageKeepsWhatCameAndTheNewestPage() async throws {
    let pages = Pages([.success(page(300...349)), .success(page(250...299, prompts: [260])), .failure(Offline())])
    let feed = feed(pages)
    try await feed.loadLatest()
    await feed.settled()
    #expect(await seqs(feed) == Array(250...349))
    #expect(await feed.window.before == cursor(250), "the pill goes on from the last page that came")
}

@Test func aTapOnTheEarlierPillWhileReachingBackGoesOnFromThere() async throws {
    let pages = Pages([.success(page(300...349)), .success(page(250...299, prompts: [260, 280])), .success(page(200...249))])
    let feed = feed(pages)
    try await feed.loadLatest()
    try await feed.loadEarlier()
    #expect(await pages.asked == [.opening(prompts: 2), .before(cursor(300)), .before(cursor(250))], "no page was asked for twice")
    #expect(await seqs(feed) == Array(200...349))
}

@Test func aSavedWindowWithoutPromptsReachesBackOnceCaughtUp() async throws {
    let pages = Pages([.success(page(50...51)), .success(page(0...39, prompts: [10, 30]))])
    let feed = feed(pages)
    await feed.seed(TranscriptWindow(generation: "g1", messages: (40...49).map { row($0, prompt: false) }, hasEarlier: true,
                                     before: cursor(40), after: Cursor("g1.49.49")))
    try await feed.loadLatest()
    await feed.settled()
    #expect(await pages.asked == [.after(Cursor("g1.49.49")), .before(cursor(40))])
    #expect(await seqs(feed) == Array(0...51))
}

// From a Mac with `transcript.context`: one round trip, with the steps between the prompts left out until they're opened.

/// The newest page `seqs` with `context`: the rows a reader reads before it, the ones in `prompts` the user's.
private func opening(_ seqs: ClosedRange<Int>, context: [Int], prompts: Set<Int> = []) -> TranscriptPage {
    var page = page(seqs)
    page.context = context.map { prompts.contains($0) ? row($0, prompt: true) : TranscriptMessage(seq: $0, uuid: "a\($0)", role: .assistant, text: "reply \($0)") }
    return page
}

@Test func aPageWithContextOpensInOneRoundTrip() async throws {
    let pages = Pages([.success(opening(300...349, context: [120, 161, 162, 163, 290], prompts: [120, 162]))])
    let feed = feed(pages)
    try await feed.loadLatest()
    await feed.settled()
    #expect(await pages.asked == [.opening(prompts: 2)])
    #expect(await seqs(feed) == [120, 161, 162, 163, 290] + Array(300...349))
    let window = await feed.window
    #expect(window.hasEarlier, "rows above the context")
    #expect(window.before == cursor(300), "kept as the Mac sent it, before the page's own rows")
}

@Test func anEmptyContextAsksForNothingMore() async throws {
    let pages = Pages([.success(opening(5...9, context: []))])
    let feed = feed(pages)
    try await feed.loadLatest()
    await feed.settled()
    #expect(await pages.asked == [.opening(prompts: 2)], "the Mac found no prompts to add: no reaching back")
    #expect(await seqs(feed) == Array(5...9))
}

@Test func openingStepsPagesInTheGapsNewestFirstAsFarAsAsked() async throws {
    let pages = Pages([.success(opening(300...349, context: [120, 161, 162, 163, 290], prompts: [120, 162])),
                       .success(page(250...299)), .success(page(200...249)), .success(page(164...199)), .success(page(100...163))])
    let feed = feed(pages)
    try await feed.loadLatest()
    try await feed.loadSteps(through: 164)
    #expect(await pages.asked == [.opening(prompts: 2), .before(cursor(300)), .before(cursor(250)), .before(cursor(200))])
    #expect(await seqs(feed) == [120, 161, 162, 163] + Array(164...349), "the live turn's steps, and the context above them kept")
    #expect(await feed.window.before == cursor(164))
    try await feed.loadSteps(through: 121)
    #expect(await seqs(feed) == Array(100...349), "the page that closed the last gap brought rows above it too")
    #expect(await feed.window.before == cursor(100))
    try await feed.loadSteps()
    #expect(await pages.asked.count == 5, "nothing left out, nothing asked")
}

@Test func theEarlierPillFillsTheStepsThenShowsRowsAboveTheContext() async throws {
    let pages = Pages([.success(opening(300...349, context: [120, 290], prompts: [120])), .success(page(250...299)), .success(page(200...249)),
                       .success(page(150...199)), .success(page(120...149)), .success(page(70...119))])
    let feed = feed(pages)
    try await feed.loadLatest()
    try await feed.loadEarlier()
    #expect(await seqs(feed) == Array(70...349), "a tap brings rows above what showed, not only the steps hidden in a turn")
    #expect(await pages.asked.last == .before(cursor(120)))
    #expect(await feed.window.hasEarlier)
}

@Test func aFailedStepsPageKeepsWhatCameAndTriesAgainFromThere() async throws {
    let pages = Pages([.success(opening(300...349, context: [120, 290], prompts: [120])), .success(page(250...299)), .failure(Offline()),
                       .success(page(200...249)), .success(page(100...199))])
    let feed = feed(pages)
    try await feed.loadLatest()
    await #expect(throws: Offline.self) { try await feed.loadSteps(through: 121) }
    #expect(await seqs(feed) == [120] + Array(250...349))
    try await feed.loadSteps(through: 121)
    #expect(await seqs(feed) == Array(100...349))
    #expect(await pages.asked.suffix(2) == [.before(cursor(250)), .before(cursor(200))])
}

@Test func liveRowsAndRepairsLandAroundTheContext() async throws {
    let pages = Pages([.success(opening(300...302, context: [120, 290], prompts: [120]))])
    let feed = feed(pages)
    try await feed.loadLatest()
    let tool = row(303, prompt: false)
    await feed.receive(.transcriptAppend(TranscriptDelta(sessionID: "s", generation: "g1", messages: [tool], cursor: Cursor("g1.303.303"))))
    let fixed = TranscriptMessage(seq: 301, uuid: "u301", role: .assistant, text: "fixed")
    let edited = TranscriptMessage(seq: 290, uuid: "a290", role: .assistant, text: "edited")
    await feed.receive(.transcriptReplace(TranscriptDelta(sessionID: "s", generation: "g1", messages: [fixed, edited], cursor: Cursor("g1.303.304"))))
    let window = await feed.window
    #expect(window.messages.map(\.seq) == [120, 290, 300, 301, 302, 303])
    #expect(window.messages[3].text == "fixed" && window.messages[1].text == "edited")
}

@Test func aSavedWindowWithContextKeepsItsGaps() async throws {
    let pages = Pages([.success(page(310...310)), .success(page(250...299)), .success(page(200...249))])
    let feed = feed(pages)
    let saved = [row(120, prompt: true), row(200, prompt: true)] + (300...309).map { row($0, prompt: false) }
    await feed.seed(TranscriptWindow(generation: "g1", messages: saved, hasEarlier: true, before: cursor(300), after: Cursor("g1.309.309")))
    try await feed.loadLatest()
    await feed.settled()
    #expect(await pages.asked == [.after(Cursor("g1.309.309"))], "two prompts held: no reaching back")
    try await feed.loadSteps(through: 201)
    #expect(await seqs(feed) == [120] + Array(200...310))
}
