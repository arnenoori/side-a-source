import Foundation
import SideACore
import SideAProtocol

/// A record line is about one message, so it settles one reply, the oldest it fits: two "yes" in one turn are two lines.
@MainActor final class ReplyReceipts {
    private struct Watch {
        var pid: Int?
        let hosted: String?
        let agent: AgentProvider
        var text: String
        let asked: String
        var transcript: URL?
        var start: UInt64
        let since: Double
        var receipt: ReplyReceipt
        let delivery: ReplyResult.Delivery
        var client: String?
        var stop = StopState.none
        var batch: String?
        var ended: (at: Double, interrupted: Bool)?
        var expired: Double?

        var state: Following { expired != nil ? .expired(receipt.stage) : Following(receipt.stage) }
        var open: Bool { if case .open = state { true } else { false } }
        var carried: Double? { if case .carried(let since) = stop { since } else { nil } }
        var letGo: Double? { if case .stopping(let letGo) = stop { letGo } else { nil } }
    }

    enum StopState: Hashable {
        case none
        /// A Stop is taking it back from the prompt, so Claude letting go of it isn't the end: that waits in `letGo` for
        /// the Stop's outcome, and stands if it found nothing.
        case stopping(letGo: Double?)
        case carried(since: Double)

        enum Event: Equatable, CaseIterable {
            case stopBegins, letGo, stopEnds, carry, joined
        }

        func next(_ event: Event, at: Double) -> StopState? {
            switch (self, event) {
            case (.none, .stopBegins): .stopping(letGo: nil)
            // Two Stops at once: the first one's let-go stays.
            case (.stopping, .stopBegins): nil
            case (.stopping, .letGo): .stopping(letGo: at)
            case (.stopping, .stopEnds): StopState.none
            case (.none, .carry), (.carried, .carry): .carried(since: at)
            case (.carried, .joined): StopState.none
            // A carried reply is never taken back or matched to a line; `stopEnds` and `carry` come only after `stopBegins`,
            // except a second Stop's on a reply the first one carried, which leaves it carried.
            default: nil
            }
        }
    }

    enum Following: Hashable {
        case open(ReplyReceipt.Stage)
        case settled(ReplyReceipt.Stage)
        case expired(ReplyReceipt.Stage)

        init(_ stage: ReplyReceipt.Stage) { self = [.typed, .held].contains(stage) ? .open(stage) : .settled(stage) }

        enum Event: Hashable {
            case stage(ReplyReceipt.Stage)
            case expire
        }

        func next(_ event: Event) -> Following? {
            switch (self, event) {
            case (.open(let stage), .stage(let to)): stage == to ? nil : Following(to)
            case (.open(let stage), .expire): .expired(stage)
            // Only Codex's app server, by id, moves one that went unsent: what a stop took back, sent again.
            case (.settled(.unsent), .stage(let to)) where to != .unsent && to != .typed: Following(to)
            case (.settled, _): nil
            // No longer followed, so a late word changes nothing: settled, it would still be left out of `receipts`.
            case (.expired, _): nil
            }
        }
    }

    enum TakeBack: Equatable {
        case cleared(from: Int)
        case left
        case absent
    }

    static let kept: Double = 300
    /// As on the app server: a Codex turn that ended without the message, with no other starting, won't take it.
    static let unseen: Double = 30
    static let patience: Double = 3600
    static let carry: Double = InterruptTiming.carried

    private weak var store: AccountStore?
    private var watches: [String: Watch] = [:]
    private var cursors: [URL: UInt64] = [:]
    /// Claude's `remove` lines still owed their `queued_command` echo, by transcript.
    private var echoes: [URL: [(text: String, at: Double)]] = [:]
    private var polling: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var expiresAt: Double?
    /// One pass at a time: two reading the same lines would give one line to two replies.
    private var scanning: Task<Void, Never>?

    /// Where `.claude` and `.codex` are: the user's home, or a test's own folder.
    private let home: URL

    init(store: AccountStore?, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.store = store
        self.home = home
    }

    /// Before typing, so that only what the transcript records after it counts. False when there is nothing to follow.
    @discardableResult func expect(_ key: String?, text: String, asked: String? = nil, live: LiveSession, delivery: ReplyResult.Delivery = .typed) -> Bool {
        guard let key else { return false }
        let transcript = live.sessionID.flatMap { transcript(live, id: $0) }
        let now = Date().timeIntervalSince1970
        watch(key, Watch(pid: live.pid, hosted: live.hosted, agent: live.provider, text: text, asked: asked ?? text, transcript: transcript,
                         start: transcript.map(Self.size) ?? 0, since: now, receipt: ReplyReceipt(id: ReplyReceipt.family(key), stage: .typed, at: now),
                         delivery: delivery))
        return true
    }

    func expect(_ key: String?, text: String, asked: String? = nil, hosted name: String, agent: AgentProvider, delivery: ReplyResult.Delivery = .typed) {
        guard let key else { return }
        let now = Date().timeIntervalSince1970
        watch(key, Watch(pid: nil, hosted: name, agent: agent, text: text, asked: asked ?? text, transcript: nil, start: 0, since: now,
                         receipt: ReplyReceipt(id: ReplyReceipt.family(key), stage: .typed, at: now), delivery: delivery))
    }

    nonisolated private static func size(_ file: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// A transcript that appeared after its reply was typed holds nothing older than it; one that was there all along but
    /// unnamed is read only from now, so an older line can't settle it.
    private func bindTranscripts() {
        for (key, watch) in watches where watch.open && (watch.pid == nil || watch.transcript == nil && watch.client == nil) {
            guard let live = store?.sessions.live.first(where: { live in watch.pid.map { live.pid == $0 } ?? (live.hosted == watch.hosted) }) else { continue }
            if watch.pid == nil {
                watches[key]?.pid = live.pid
                changed()
            }
            guard watch.transcript == nil, watch.client == nil, let id = live.sessionID, let file = transcript(live, id: id) else { continue }
            let created = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0
            watches[key]?.transcript = file
            watches[key]?.start = created >= watch.since - 2 ? 0 : Self.size(file)
        }
    }

    /// Before Codex's app server is asked, under the `clientUserMessageId` its items will carry.
    func expect(_ key: String?, text: String, asked: String? = nil, live: LiveSession, client: String, delivery: ReplyResult.Delivery) {
        guard let key else { return }
        let now = Date().timeIntervalSince1970
        watch(key, Watch(pid: live.pid, hosted: nil, agent: .codex, text: text, asked: asked ?? text, transcript: nil, start: 0, since: now,
                         receipt: ReplyReceipt(id: ReplyReceipt.family(key), stage: .typed, at: now),
                         delivery: delivery, client: client))
    }

    private func transcript(_ live: LiveSession, id: String) -> URL? {
        switch live.provider {
        case .claude: return AgentActivity.transcript(projects: home.appendingPathComponent(".claude/projects"), cwd: live.cwd, id: id)
        case .codex:
            let codexHome = store?.remote.codex.home(of: live).map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex")
            return CodexInputEvidence.rollout(sessions: codexHome.appendingPathComponent("sessions"), id: id)
        case .antigravity, .custom, .unknown: return nil
        }
    }

    private func stop(_ key: String, _ event: StopState.Event, at: Double = Date().timeIntervalSince1970) {
        if let next = watches[key]?.stop.next(event, at: at) { watches[key]?.stop = next }
    }

    private func watch(_ key: String, _ watch: Watch) {
        watches[ReplyReceipt.family(key)] = watch
        changed()
    }

    func follows(_ key: String?) -> Bool {
        guard let key, let watch = watches[ReplyReceipt.family(key)] else { return false }
        return watch.receipt.stage != .unsent
    }

    func forget(_ key: String?) {
        guard let key, watches.removeValue(forKey: ReplyReceipt.family(key)) != nil else { return }
        changed()
    }

    /// An earlier attempt of this reply went in: a retry after a lost answer is answered from it, never sent again. Only
    /// when it says the same: other words under that key are another message, which an answer from this one would swallow.
    /// A retry under the first attempt's very key never gets here; the server's idempotency record replays it.
    func answer(_ key: String?, text: String) -> ReplyResult.Delivery? {
        guard let key, !ReplyReceipt.types(key, typed: Set(watches.filter { $0.value.receipt.stage != .unsent }.keys)),
              let watch = watches[ReplyReceipt.family(key)], watch.asked == text else { return nil }
        return watch.delivery
    }

    func typed(_ key: String?) -> String? {
        key.flatMap { watches[ReplyReceipt.family($0)]?.text }
    }

    struct Turn: Equatable {
        let id: String
        let text: String
        let at: Double
    }

    /// Read synchronously: the moved-on check is one main-actor step and can't wait for the next pass.
    func turn(_ live: LiveSession) -> Turn? {
        guard let id = live.sessionID, let file = transcript(live, id: id) else { return nil }
        return Self.newest(file, agent: live.provider)
    }

    /// A turn that began before the last 512 KB can't be told from another's, so it is none.
    nonisolated static func newest(_ file: URL, agent: AgentProvider) -> Turn? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let from = size > 512 << 10 ? size - (512 << 10) : 0
        guard (try? handle.seek(toOffset: from)) != nil, let data = try? handle.readToEnd() else { return nil }
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        if from > 0, !lines.isEmpty { lines.removeFirst() }
        var prompt: String?
        for line in lines.reversed() {
            switch agent {
            case .claude:
                if let turn = ClaudeQueueEvidence.turn(line) { return Turn(id: turn.id, text: turn.text, at: turn.at) }
            case .codex:
                // Walking back, the last prompt seen before `task_started` is the turn's first.
                if let started = CodexInputEvidence.started(line) { return Turn(id: started.id, text: prompt ?? "", at: started.at) }
                if let words = CodexInputEvidence.prompt(line) { prompt = words }
            case .antigravity, .custom, .unknown: return nil
            }
        }
        return nil
    }

    func codex(client: String, _ stage: ReplyReceipt.Stage, reason: String? = nil) {
        for (key, watch) in watches where watch.client == client && watch.receipt.stage != .read { settle(key, stage, reason: reason) }
    }

    func codex(client: String, becomes next: String) {
        for (key, watch) in watches where watch.client == client { watches[key]?.client = next }
    }

    func unsent(_ key: String, reason: String) {
        let key = ReplyReceipt.family(key)
        Task {
            // A dialog that opens right after Claude queued it also reads as unsent on screen.
            await scan()
            guard watches[key]?.state == .open(.typed) else { return }
            settle(key, .unsent, reason: reason, batch: true)
        }
    }

    /// One sent to wait for the turn (Codex's Tab) isn't the step's, and stays.
    func stopping(hosted name: String) async -> [(key: String, text: String)] {
        await scan()
        let open = watches.filter { $0.value.hosted == name && $0.value.open && $0.value.carried == nil && $0.value.delivery != .queued }
            .sorted { $0.value.since < $1.value.since }
        for (key, _) in open { stop(key, .stopBegins) }
        return open.map { ($0.key, $0.value.text) }
    }

    /// What the Stop came to for `keys` (from `stopping`). A plain Stop gives back what it cleared from the prompt;
    /// Interrupt and Send (`carry`) keeps it for the message that follows. Nil: Esc never went.
    func stopped(_ keys: [String], _ outcome: TakeBack?, carry: Bool) async {
        // The "let go" lines Claude wrote while the Stop looked are read first, or the next pass would settle them as
        // let go once `stopping` is off.
        await scan()
        let now = Date().timeIntervalSince1970
        for (index, key) in keys.enumerated() {
            let letGo = watches[key]?.letGo
            stop(key, .stopEnds)
            guard let watch = watches[key], watch.open else { continue }
            switch outcome {
            case .cleared(let from) where index >= from:
                if carry { stop(key, .carry, at: now); changed() } else { settle(key, .unsent, reason: ReplyReceipt.stopped(agent: watch.agent)) }
            case .left:
                settle(key, .unsent, reason: "The stop put it back in \(watch.agent.title)'s prompt on the Mac, unsent.")
            // Nothing in the prompt: the transcript's own word, held back while the Stop looked, decides.
            default:
                if let letGo { settle(key, .unsent, at: letGo, reason: Self.letGo, batch: true) }
            }
        }
    }

    func carried(hosted name: String) -> [(key: String, text: String)] {
        watches.filter { $0.value.hosted == name && $0.value.carried != nil && $0.value.open }.sorted { $0.value.since < $1.value.since }
            .map { ($0.key, $0.value.text) }
    }

    func join(_ keys: [String], with key: String?, text: String) {
        guard !keys.isEmpty else { return }
        let batch = key.map(ReplyReceipt.family) ?? UUID().uuidString
        if watches[batch] != nil { watches[batch]?.batch = batch; watches[batch]?.text = text }
        for key in keys where watches[key] != nil {
            stop(key, .joined)
            watches[key]?.text = text
            watches[key]?.batch = batch
            settle(key, .typed)
        }
    }

    func release(_ keys: [String]) {
        for key in keys { if let watch = watches[key], watch.open { settle(key, .unsent, reason: ReplyReceipt.stopped(agent: watch.agent)) } }
    }

    private static let letGo = "Claude let go of it unread."

    /// A queued Codex reply is left out until it settles: the phone shows it after this turn, and `held` would say sooner.
    func receipts(_ live: LiveSession) -> [ReplyReceipt]? {
        let rows = watches.values.filter { $0.pid == live.pid && $0.expired == nil && !($0.delivery == .queued && $0.open) }
            .map(\.receipt).sorted { $0.at < $1.at }
        return rows.isEmpty ? nil : rows
    }

    private func settle(_ key: String, _ stage: ReplyReceipt.Stage, at: Double = Date().timeIntervalSince1970, reason: String? = nil, batch: Bool = false) {
        let keys = batch ? watches[key]?.batch.map { group in watches.filter { $0.value.batch == group }.map(\.key) } ?? [key] : [key]
        for key in keys {
            guard let watch = watches[key], watch.state.next(.stage(stage)) != nil else { continue }
            watches[key]?.receipt = ReplyReceipt(id: key, stage: stage, at: at, reason: reason)
            RemoteLog.shared("receipts: \(key.prefix(8)) \(stage.rawValue) in \(watch.pid.map { "pid \($0)" } ?? watch.hosted ?? "?")")
        }
        changed()
    }

    private func changed() {
        follow()
        scheduleExpiry()
        store?.remote.events?.liveChanged()
    }

    private func follow() {
        guard watches.values.contains(where: \.open) else {
            polling?.cancel()
            polling = nil
            cursors.removeAll()
            echoes.removeAll()
            return
        }
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                await self?.scan()
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func scheduleExpiry() {
        let deadline = watches.values.lazy.filter { !$0.open }.map { ($0.expired ?? $0.receipt.at) + Self.kept }.min()
        guard deadline != expiresAt else { return }
        expiry?.cancel()
        expiresAt = deadline
        guard let deadline else { expiry = nil; return }
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline - Date().timeIntervalSince1970)))
            guard !Task.isCancelled, let self else { return }
            expiresAt = nil
            expiry = nil
            let now = Date().timeIntervalSince1970
            let count = watches.count
            watches = watches.filter { $0.value.open || ($0.value.expired ?? $0.value.receipt.at) + Self.kept > now }
            if watches.count != count { changed() } else { scheduleExpiry() }
        }
    }

    private func scan() async {
        if let scanning { return await scanning.value }
        let pass = Task { await self.pass() }
        scanning = pass
        defer { scanning = nil }
        return await pass.value
    }

    private func pass() async {
        let now = Date().timeIntervalSince1970
        bindTranscripts()
        let alive = Set(store?.sessions.live.map(\.pid) ?? [])
        let panes = Set(store?.hosted.sessions.map(\.name) ?? [])
        for (key, watch) in watches where watch.open {
            if watch.pid.map({ !alive.contains($0) }) ?? !panes.contains(watch.hosted ?? "") {
                settle(key, .unsent, reason: "The session ended before \(watch.agent.title) read it.")
            } else if let carried = watch.carried, now - carried > Self.carry {
                settle(key, .unsent, reason: ReplyReceipt.stopped(agent: watch.agent))
            } else if now - watch.since > Self.patience, watch.state.next(.expire) != nil {
                watches[key]?.expired = now
                RemoteLog.shared("receipts: \(key.prefix(8)) no word in an hour, no longer followed")
                changed()
            }
        }
        let files = Set(watches.values.filter(\.open).compactMap(\.transcript))
        cursors = cursors.filter { files.contains($0.key) }
        echoes = echoes.filter { files.contains($0.key) }
        for file in files {
            let from = cursors[file] ?? watches.values.filter { $0.open && $0.transcript == file }.map(\.start).min() ?? 0
            let (lines, end) = await Task.detached { Self.lines(file, from: from) }.value
            guard let agent = watches.values.first(where: { $0.open && $0.transcript == file })?.agent else { continue }
            cursors[file] = end
            for (offset, line) in lines {
                if agent == .codex {
                    if let event = CodexInputEvidence.event(line) { codex(event, at: offset, in: file) }
                } else if agent == .claude, let event = ClaudeQueueEvidence.event(line) {
                    claude(event, at: offset, in: file)
                }
            }
        }
        for (key, watch) in watches where watch.open {
            if let ended = watch.ended, now - ended.at > Self.unseen, watch.receipt.stage == .typed {
                settle(key, .unsent, reason: ended.interrupted
                    ? "The interrupt stopped Codex before it read it. It may be back in Codex's prompt on the Mac."
                    : "Codex finished its turn without reading it.")
            }
        }
    }

    private func owner(of text: String, at offset: UInt64, in file: URL, _ stages: Set<ReplyReceipt.Stage>, letGo: Bool = false,
                       match: (String, String) -> ClaudeQueueEvidence.Match?) -> String? {
        var best: (key: String, since: Double)?
        for (key, watch) in watches where watch.transcript == file && watch.start <= offset && watch.open && watch.carried == nil {
            // One whose letting go is already held back has had its line.
            guard stages.contains(watch.receipt.stage), !(letGo && watch.letGo != nil), match(text, watch.text) != nil else { continue }
            if let best, best.since <= watch.since { continue }
            best = (key, watch.since)
        }
        return best?.key
    }

    private func claude(_ event: ClaudeQueueEvidence.Event, at offset: UInt64, in file: URL) {
        let match = ClaudeQueueEvidence.match
        switch event {
        case .held(let text, let at):
            if let key = owner(of: text, at: offset, in: file, [.typed], match: match) { settle(key, .held, at: at, batch: true) }
        case .read(let text, let at, let from):
            echoes[file]?.removeAll { at - $0.at > 60 }
            if from == .attachment, let echo = echoes[file]?.firstIndex(where: { match(text, $0.text) != nil }) {
                echoes[file]?.remove(at: echo)
                return
            }
            if from == .removed { echoes[file, default: []].append((text, at)) }
            if let key = owner(of: text, at: offset, in: file, [.typed, .held], match: match) { settle(key, .read, at: at, batch: true) }
        case .letGo(let text, let at):
            // Esc during a Stop lets go of what it puts back in the prompt; the Stop says what came of it, and this line
            // waits for it: the cursor is past it already, so it can't be read again.
            guard let key = owner(of: text, at: offset, in: file, [.typed, .held], letGo: true, match: match) else { return }
            if case .stopping? = watches[key]?.stop {
                stop(key, .letGo, at: at)
                return
            }
            settle(key, .unsent, at: at, reason: Self.letGo, batch: true)
        }
    }

    private func codex(_ event: CodexInputEvidence.Event, at offset: UInt64, in file: URL) {
        switch event {
        case .read(let text, let at):
            guard let key = owner(of: text, at: offset, in: file, [.typed, .held], match: CodexInputEvidence.match) else { return }
            watches[key]?.ended = nil
            settle(key, .read, at: at, batch: true)
        case .ended, .started:
            for (key, watch) in watches where watch.transcript == file && watch.start <= offset && watch.open {
                if case .ended(let at, let interrupted) = event { watches[key]?.ended = (at, interrupted) } else { watches[key]?.ended = nil }
            }
        }
    }

    nonisolated private static func lines(_ url: URL, from offset: UInt64) -> ([(UInt64, Substring)], UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return ([], offset) }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd(),
              let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return ([], offset) }
        let text = String(decoding: data[...end], as: UTF8.self)
        var lines: [(UInt64, Substring)] = [], at = offset
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
            if !line.isEmpty { lines.append((at, line)) }
            at += UInt64(line.utf8.count + 1)
        }
        return (lines, offset + UInt64(end - data.startIndex + 1))
    }
}
