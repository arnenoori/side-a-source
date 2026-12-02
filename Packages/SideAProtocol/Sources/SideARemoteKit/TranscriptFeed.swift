import Foundation
import SideAProtocol

public struct TranscriptWindow: Sendable, Equatable {
    public var generation: String
    /// Ascending seq, contiguous but for the steps an opening page left out between its context rows
    /// (`TranscriptPage.context`): there seq jumps, until `TranscriptFeed.loadSteps` pages them in.
    public var messages: [TranscriptMessage]
    public var hasEarlier: Bool
    public var repairing: Bool
    /// Where the rows before the window start and where the Mac's view of the session stood at its last row: what a phone
    /// keeps with the rows it saves, so the next open asks only for what came after.
    public var before: Cursor?
    public var after: Cursor?
    public init(generation: String = "", messages: [TranscriptMessage] = [], hasEarlier: Bool = false, repairing: Bool = false,
                before: Cursor? = nil, after: Cursor? = nil) {
        self.generation = generation; self.messages = messages; self.hasEarlier = hasEarlier; self.repairing = repairing
        self.before = before; self.after = after
    }
}

/// One session's transcript: a window of messages kept correct against the paged API. The stream
/// is for speed; whenever it skips, the window is repaired from `after` pages.
public actor TranscriptFeed {
    public let sessionID: SessionKey
    public private(set) var window = TranscriptWindow()

    typealias Fetch = @Sendable (RemoteClient.Page) async throws -> TranscriptPage
    private let fetch: Fetch
    private let subscribe: @Sendable (SessionKey, Cursor?) async -> Void
    private let unsubscribe: @Sendable (SessionKey) async -> Void
    private var watchers: [UUID: AsyncStream<TranscriptWindow>.Continuation] = [:]
    private var before: Cursor?
    /// The latest `after` cursor from a page or a delta; sent back unchanged, never built here.
    public private(set) var cursor: Cursor?
    private var buffered: [ServerEvent] = []
    private var repair: Task<Void, Never>?
    private var closed = false
    /// A reset dropped the cursor and the newest page hasn't arrived: the window held is the old generation's, shown
    /// until it does, and nothing streams into it.
    private var reloading = false
    /// The cursor a reset dropped: the rows held are still the Mac's unless it says otherwise, so a reload asks from here.
    private var stale: Cursor?
    private var reload: Task<Void, Never>?
    private let reloadWait: Duration
    private let opening: Int
    private var reaching: Task<Void, Never>?
    /// How many of `window.messages` come before its contiguous rows: an opening page's context, with steps left out
    /// between them. `before` points before the contiguous rows, so paging back from it fills those gaps first.
    private var head = 0
    /// The page installed had context: the Mac reached back for the prompts itself.
    private var answered = false
    private var filling: Task<Void, Error>?

    /// `opening`: how many of the user's messages a window reaches back for once it is loaded (`openingPrompts`).
    init(sessionID: SessionKey, reloadWait: Duration = .milliseconds(500), opening: Int = TranscriptFeed.openingPrompts, fetch: @escaping Fetch,
         subscribe: @escaping @Sendable (SessionKey, Cursor?) async -> Void, unsubscribe: @escaping @Sendable (SessionKey) async -> Void) {
        self.sessionID = sessionID; self.reloadWait = reloadWait; self.opening = opening; self.fetch = fetch; self.subscribe = subscribe
        self.unsubscribe = unsubscribe
    }

    /// The highest contiguous seq held; -1 before anything is.
    public var last: Int { window.messages.last?.seq ?? -1 }
    /// The lowest of the contiguous rows.
    private var first: Int? { head < window.messages.count ? window.messages[head].seq : nil }
    var loaded: Bool { !window.generation.isEmpty && !reloading }

    /// Rows saved from an earlier open, shown at once and brought up to date by `loadLatest` from their cursor. Nothing
    /// happens once the feed holds rows of its own.
    public func seed(_ saved: TranscriptWindow) {
        guard window.messages.isEmpty, !saved.messages.isEmpty, let after = saved.after, !saved.generation.isEmpty else { return }
        window = saved
        window.repairing = false
        head = Self.contiguousStart(saved.messages)
        before = saved.before
        cursor = after
    }

    /// Where the last run of consecutive seqs starts in `messages`.
    static func contiguousStart(_ messages: [TranscriptMessage]) -> Int {
        var start = max(messages.count - 1, 0)
        while start > 0, messages[start - 1].seq == messages[start].seq - 1 { start -= 1 }
        return start
    }

    /// The newest page, or, when rows are already held, only what came after them: the rows on screen are kept as they are
    /// (same ids, same order) and the new ones join their end, so a reconnect or a reopen never rebuilds what is shown.
    public func loadLatest() async throws {
        let resumed = try await resume()
        // The Mac answers a cursor from a view it has since rebuilt with the newest page, never with `context`. Unless that page
        // holds the prompts itself, the view opens as a first open does, prompts and all in one round trip, rather than
        // reaching back for them a page at a time.
        if let page = resumed.page, opening == 0 || page.messages.filter({ $0.role == .user }).count >= opening {
            await install(page)
        } else if !resumed.done {
            await install(try await fetch(opening > 0 ? .opening(prompts: opening) : .latest))
        }
        reachBack()
    }

    static let resumePages = 40

    /// Catches the window up from its cursor. `done` when it did; otherwise `page` is the newest page the Mac gave instead
    /// (another generation), if it gave one, and the held rows are not the Mac's any more.
    private func resume() async throws -> (done: Bool, page: TranscriptPage?) {
        guard !window.messages.isEmpty, let start = cursor ?? stale else { return (false, nil) }
        var from = start
        for _ in 0..<Self.resumePages {
            let page = try await fetch(.after(from))
            if page.reset || page.generation != window.generation { return (false, page) }
            merge(page.messages)
            replaceHeld(page.replaced)
            cursor = page.after
            from = page.after
            if !page.hasMoreAfter {
                stale = nil
                reloading = false
                publish()
                // Closed while the page came: the screen has gone, and so has its subscription.
                if !closed { await subscribe(sessionID, cursor) }
                return (true, nil)
            }
        }
        return (false, nil)
    }

    private func install(_ page: TranscriptPage) async {
        let context = (page.context ?? []).filter { $0.seq < page.messages.first?.seq ?? .max }
        window = TranscriptWindow(generation: page.generation, messages: context + page.messages)
        head = page.messages.isEmpty ? 0 : context.count
        answered = page.context != nil
        before = page.before
        window.hasEarlier = hasEarlier
        cursor = page.after
        stale = nil
        reloading = false
        publish()
        if !closed { await subscribe(sessionID, cursor) }
    }

    public func loadEarlier() async throws {
        // Asked while the window is still reaching back: those pages come first, and this one goes on from them.
        if let reaching { await reaching.value }
        if head > 0, let top = window.messages.first?.seq {
            // The reader asked for rows above the context: the steps between come first, and the page that brings the last
            // of them may hold some.
            try await loadSteps(through: top)
            guard head == 0, (window.messages.first?.seq ?? 0) >= top else { return }
        }
        guard let before, loaded else { return }
        let page: TranscriptPage
        do { page = try await fetch(.before(before)) } catch let failure as RemoteFailure where failure.status == 410 { return await reset() }
        // Asked twice from the same rows, the window may have paged past them meanwhile: this answers a place it has left.
        guard self.before == before else { return }
        guard page.generation == window.generation, !page.reset else { return await reset() }
        let first = window.messages.first?.seq ?? Int.max
        window.messages.insert(contentsOf: page.messages.filter { $0.seq < first }, at: 0)
        self.before = page.before
        window.hasEarlier = hasEarlier
        publish()
    }

    /// The steps an opening page left out between its context rows, as when the reader opens a turn's steps: paged in from
    /// `before`, newest first, until the contiguous rows reach `seq` (the start of the gap opened) or the context's start.
    public func loadSteps(through seq: Int = 0) async throws {
        if let reaching { await reaching.value }
        if let filling { try await filling.value }
        guard head > 0, let first, first > seq else { return }
        let task = Task { try await self.fill(through: seq) }
        filling = task
        defer { if filling == task { filling = nil } }
        try await task.value
    }

    /// Pages one fill takes at most, each cut at the Mac's page budget (96 KiB): a gap spans at most the last two turns.
    static let stepPages = 50

    private func fill(through seq: Int) async throws {
        let generation = window.generation
        for _ in 0..<Self.stepPages {
            guard head > 0, let from = before, let first, first > seq, loaded, !closed, window.generation == generation else { return }
            let page: TranscriptPage
            do { page = try await fetch(.before(from)) } catch let failure as RemoteFailure where failure.status == 410 { return await reset() }
            guard page.generation == window.generation, !page.reset else { return await reset() }
            guard before == from else { return }
            let earlier = page.messages.filter { $0.seq < first }
            guard let low = earlier.first?.seq else { return }
            let kept = window.messages[..<head].filter { $0.seq < low }
            window.messages = kept + earlier + window.messages[head...]
            head = kept.count
            before = page.before
            window.hasEarlier = hasEarlier
            publish()
        }
    }

    /// Rows before the first held: above a context, only when it doesn't start the conversation.
    private var hasEarlier: Bool { head > 0 ? (window.messages.first?.seq ?? 0) > 0 : before != nil }

    /// Unsubscribes; the engine forgets this feed.
    public func close() async {
        closed = true
        repair?.cancel()
        reload?.cancel()
        reaching?.cancel()
        filling?.cancel()
        for watcher in watchers.values { watcher.finish() }
        watchers = [:]
        await unsubscribe(sessionID)
    }

    /// Each window from now on, until `close`. Every caller gets its own stream: one that ends, as when its task is
    /// cancelled, ends no other's.
    public func windows() -> AsyncStream<TranscriptWindow> {
        let (stream, continuation) = AsyncStream.makeStream(of: TranscriptWindow.self, bufferingPolicy: .bufferingNewest(1))
        guard !closed else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        watchers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.drop(id) } }
        return stream
    }

    private func drop(_ watcher: UUID) { watchers[watcher] = nil }

    /// Waits for a repair or a reach back in progress, for tests and callers that need a settled window.
    public func settled() async {
        await repair?.value
        await reaching?.value
    }

    /// A `transcript.*` event for this session.
    func receive(_ event: ServerEvent) async {
        guard !closed else { return }
        if repair != nil, window.repairing {
            if case .transcriptReset = event { repair?.cancel() } else { return buffered.append(event) }
        }
        switch event {
        case .transcriptAppend(let delta):
            guard loaded else { return }
            guard delta.generation == window.generation else { return await reset() }
            guard let first = delta.messages.first else { return }
            if first.seq <= last + 1 {
                merge(delta.messages)
                cursor = delta.cursor
                publish()
            } else {
                buffered = [event]
                startRepair()
            }
        case .transcriptReplace(let delta):
            guard loaded, delta.generation == window.generation else { return }
            replaceHeld(delta.messages)
            cursor = delta.cursor
            publish()
        case .transcriptReset:
            await reset()
        default:
            break
        }
    }

    /// Starts again from the newest page. The old window stays on screen until it arrives, and a page that can't be had
    /// is asked for again until it can: nothing else would, as every append is dropped meanwhile.
    func reset() async {
        repair = nil
        buffered = []
        reloading = true
        window.repairing = false
        stale = cursor ?? stale
        cursor = nil
        publish()
        do { try await loadLatest() } catch { startReload() }
    }

    /// The Mac is reachable again: ask for the page now rather than when the wait ends.
    func reloadNow() {
        guard reloading, !closed else { return }
        startReload()
    }

    private func startReload() {
        reload?.cancel()
        reload = Task {
            var wait = reloadWait
            while reloading, !Task.isCancelled {
                try? await Task.sleep(for: wait)
                guard reloading, !Task.isCancelled else { return }
                do { try await loadLatest() } catch { wait = min(wait * 2, .seconds(8)) }
            }
        }
    }

    private func startRepair() {
        window.repairing = true
        publish()
        repair = Task { await self.repairNow() }
    }

    private func repairNow() async {
        defer { if !Task.isCancelled { repair = nil } }
        var wait = reloadWait
        for _ in 0..<50 {
            do {
                while let from = cursor {
                    let page = try await fetch(.after(from))
                    guard !Task.isCancelled else { return }
                    guard page.generation == window.generation, !page.reset else { return await reset() }
                    merge(page.messages)
                    replaceHeld(page.replaced)
                    cursor = page.after
                    if !page.hasMoreAfter { break }
                }
            } catch let failure as RemoteFailure where failure.status == 410 {
                return await reset()
            } catch {
                // Asked again, as a reload is: the delta that found the gap held the newest rows, and no other may come to
                // start a repair. Those that do meanwhile wait for the pages, as before.
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, !closed else { return }
                wait = min(wait * 2, .seconds(8))
                continue
            }
            let pending = buffered
            buffered = []
            var gap = false
            for event in pending {
                switch event {
                case .transcriptAppend(let delta) where delta.generation == window.generation:
                    if let first = delta.messages.first, first.seq > last + 1 {
                        gap = true
                        buffered.append(event)
                    } else if delta.messages.last.map({ $0.seq > last }) ?? false {
                        // Only a delta that reaches past the pages adds anything; its cursor is then the newest.
                        merge(delta.messages)
                        cursor = delta.cursor
                    }
                case .transcriptReplace(let delta) where delta.generation == window.generation:
                    replaceHeld(delta.messages)
                case .transcriptAppend, .transcriptReplace:
                    return await reset()
                default:
                    break
                }
            }
            if !gap { break }
        }
        window.repairing = false
        publish()
    }

    private func merge(_ messages: [TranscriptMessage]) {
        for message in messages.sorted(by: { $0.seq < $1.seq }) {
            if message.seq == last + 1 || window.messages.isEmpty {
                window.messages.append(message)
            } else {
                replaceHeld([message])
            }
        }
    }

    private func replaceHeld(_ messages: [TranscriptMessage]) {
        guard let first else { return }
        for message in messages {
            if message.seq >= first && message.seq <= last {
                window.messages[head + message.seq - first] = message
            } else if let index = window.messages[..<head].firstIndex(where: { $0.seq == message.seq }) {
                window.messages[index] = message
            }
        }
    }

    /// The user's messages an opened window reaches back for. The newest page of a long turn can be all steps, which fold
    /// behind one line ("Working for 4m") and leave the screen nearly empty; with the last two prompts the reader sees what
    /// the turn is doing and the exchange before it.
    public static let openingPrompts = 2
    /// Pages past the newest that the window takes for them at most: each is cut at the Mac's page budget (96 KiB).
    static let openingPages = 3

    private var prompts: Int { window.messages.filter { $0.role == .user }.count }

    /// For a Mac without `transcript.context`.
    private func reachBack() {
        reaching?.cancel()
        reaching = nil
        guard opening > 0, !closed, loaded, !answered, head == 0, let from = before, prompts < opening else { return }
        reaching = Task { await self.reach(from) }
    }

    /// The earlier pages, shown in one go once they are all in: the rows on screen stay as they are and the earlier ones
    /// join above them, so the reader's place at the end holds.
    private func reach(_ from: Cursor) async {
        let generation = window.generation
        var rows: [TranscriptMessage] = []
        var next: Cursor? = from
        var held = prompts
        for _ in 0..<Self.openingPages {
            guard let cursor = next, held < opening, !Task.isCancelled else { break }
            let page: TranscriptPage
            do {
                page = try await fetch(.before(cursor))
            } catch {
                // The pages already in still show; the earlier-messages pill fetches the rest when asked.
                break
            }
            guard page.generation == generation, !page.reset else { return }
            rows = page.messages + rows
            held += page.messages.filter { $0.role == .user }.count
            next = page.before
        }
        // A reset or a reload since, or a page the reader asked for, moved the window's start.
        guard !Task.isCancelled, loaded, window.generation == generation, before == from else { return }
        let first = window.messages.first?.seq ?? Int.max
        let earlier = rows.filter { $0.seq < first }
        guard !earlier.isEmpty else { return }
        window.messages.insert(contentsOf: earlier, at: 0)
        before = next
        window.hasEarlier = hasEarlier
        publish()
    }

    private func publish() {
        window.before = before
        window.after = cursor ?? stale
        for watcher in watchers.values { watcher.yield(window) }
    }
}
