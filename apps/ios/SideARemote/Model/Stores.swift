import Foundation
import Observation
import SideAProtocol
import SideASessionKit
import SideARemoteKit

enum SessionPhase: Int, CaseIterable, Comparable {
    case needsYou, working, ready, idle

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .working: "Working"
        case .ready: "Ready"
        case .idle: "Idle"
        }
    }

    init(_ session: RemoteSession) {
        if !session.openRequests.isEmpty || session.status == .waiting { self = .needsYou }
        else if session.status == .working || session.status == .starting { self = .working }
        else if session.status == .finished { self = .ready }
        else { self = .idle }
    }
}

struct SessionExtras: Hashable {
    var startedAt: Date
    var lastReply: String?
}

enum GroupBy: String, CaseIterable, Identifiable, Codable {
    case project, account, none
    var id: String { rawValue }
    var title: String { self == .none ? "None" : rawValue.capitalized }
}

@Observable
final class SessionsStore {
    nonisolated deinit {}

    private(set) var sessions: [RemoteSession]
    private(set) var extras: [SessionKey: SessionExtras]
    var prefs: ListPrefs { didSet { if prefs != oldValue { ListPrefsStore.save(prefs, mac: macID, in: defaults) } } }
    var groupBy: GroupBy { get { prefs.groupBy } set { prefs.groupBy = newValue } }
    var sortBy: SortBy { get { prefs.sortBy } set { prefs.sortBy = newValue } }
    var idleExpanded: Bool { get { prefs.idleExpanded } set { prefs.idleExpanded = newValue } }
    @ObservationIgnored var title: (RemoteSession) -> String = \.title

    @ObservationIgnored private let macID: String
    @ObservationIgnored private let defaults: UserDefaults

    private var buckets: [SessionPhase: [RemoteSession]] = [:]
    /// `buckets` as the list shows them, each held row back in Needs you as it was answered.
    private var listedBuckets: [SessionPhase: [RemoteSession]] = [:]

    /// Rows answered from the list, held where they were while what was sent shows (`AnswerHold`).
    var held: [SessionKey: AnswerHold] = [:] {
        didSet {
            guard Set(held.keys) != Set(oldValue.keys) else { return }
            for id in oldValue.keys where held[id] == nil { released[id, default: 0] += 1 }
            rebucket()
        }
    }
    /// How often each row has been let go after a hold. The list keys a row by it too (`listID`), so a held row leaves as
    /// it looked and the session comes in where it is now, rather than one row changing into the other on its way.
    private(set) var released: [SessionKey: Int] = [:]
    /// When a row last joined, left or moved within Needs you as listed, for `AnswerHold.settled`.
    @ObservationIgnored private(set) var movedAt: Date?

    /// Hosted sessions this phone just started with a prompt, by hosted name: until the CLI takes its first turn the Mac
    /// reports them idle, and `launched` shows that as starting so the row never visits Idle.
    @ObservationIgnored var launching: [String: Date] = [:]

    init(_ sessions: [RemoteSession], extras: [SessionKey: SessionExtras] = [:], macID: String = "", defaults: UserDefaults = .standard) {
        self.sessions = sessions; self.extras = extras; self.macID = macID; self.defaults = defaults
        prefs = ListPrefsStore.load(mac: macID, in: defaults)
        rebucket()
        movedAt = nil
    }

    func session(_ id: SessionKey) -> RemoteSession? { sessions.first { $0.id == id } }

    /// Sessions whose key changed, old key to new, as the Mac named them (`RemoteState.replaced`).
    private(set) var replaced: [SessionKey: SessionKey] = [:]
    func noteReplaced(_ keys: [SessionKey: SessionKey]) { if replaced != keys { replaced = keys } }

    func setQueued(_ queued: [QueuedReply], for id: SessionKey) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].queued = queued.isEmpty ? nil : queued
    }

    func replace(_ sessions: [RemoteSession], finished: [SessionKey: FinishedSession], now: Date = .now) {
        let sessions = launched(sessions, now: now)
        // Gone from the list, a quit session is done being quit: resumed later under the same id, it opens again.
        ended.formIntersection(sessions.map(\.id))
        var started = false
        for session in sessions where extras[session.id] == nil {
            extras[session.id] = SessionExtras(startedAt: session.statusAt.map { Date(timeIntervalSince1970: $0) } ?? now)
            started = true
        }
        for (id, done) in finished { extras[id]?.lastReply = done.summary }
        if self.sessions != sessions {
            self.sessions = sessions
            rebucket()
        } else if started {
            rebucket()
        }
    }

    /// Rows per phase. Within a phase the order is fixed (newest started first), so rows only move
    /// when their phase changes.
    func rows(_ phase: SessionPhase) -> [RemoteSession] { buckets[phase] ?? [] }

    /// `rows`, with the held rows where the list keeps them.
    func listed(_ phase: SessionPhase) -> [RemoteSession] { listedBuckets[phase] ?? [] }

    /// Sessions this phone quit. A page open on one pops back to the list; the row leaves the Mac's list a moment later.
    private(set) var ended: Set<SessionKey> = []

    func markEnded(_ ids: some Sequence<SessionKey>) { ended.formUnion(ids) }
    func restoreEnded(_ id: SessionKey, wasEnded: Bool) { if !wasEnded { ended.remove(id) } }

    private func rebucket() {
        let sorted = sessions.sorted { (extras[$0.id]?.startedAt ?? .distantPast) > (extras[$1.id]?.startedAt ?? .distantPast) }
        buckets = Dictionary(grouping: sorted, by: SessionPhase.init)
        let before = listedBuckets[.needsYou]?.map(\.id) ?? []
        listedBuckets = held.isEmpty ? buckets : Dictionary(grouping: sorted.map { held[$0.id]?.row ?? $0 }, by: SessionPhase.init)
        if listedBuckets[.needsYou]?.map(\.id) ?? [] != before { movedAt = .now }
    }

    func sorted(_ rows: [RemoteSession]) -> [RemoteSession] {
        let key: (RemoteSession) -> (String, String)
        switch sortBy {
        case .newest: return rows
        case .name: key = { (self.title($0), "") }
        case .project: key = { ($0.project, self.title($0)) }
        }
        return rows.enumerated().map { (key: key($1), index: $0, row: $1) }.sorted { a, b in
            let first = a.key.0.localizedStandardCompare(b.key.0)
            if first != .orderedSame { return first == .orderedAscending }
            let second = a.key.1.localizedStandardCompare(b.key.1)
            return second == .orderedSame ? a.index < b.index : second == .orderedAscending
        }.map(\.row)
    }

    /// `leading` rows (a booting hosted session that has no row yet) join the phase ahead of the Mac's, newest first.
    func groups(_ phase: SessionPhase, leading: [RemoteSession] = [], where include: (RemoteSession) -> Bool = { _ in true })
        -> [(title: String?, rows: [RemoteSession])] {
        let rows = sorted((leading + listed(phase)).filter(include))
        guard groupBy != .none else { return [(nil, rows)] }
        var order: [String] = []
        var byKey: [String: [RemoteSession]] = [:]
        for row in rows {
            let key = groupBy == .project ? row.project : (row.accountName ?? "No account")
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(row)
        }
        if sortBy != .newest { order.sort { $0.localizedStandardCompare($1) == .orderedAscending } }
        return order.map { ($0, byKey[$0] ?? []) }
    }

    func matches(_ session: RemoteSession, _ query: String) -> Bool {
        SessionSearch.matches(query, fields: [title(session), session.title, session.project, session.branch, session.accountName, session.model])
    }

    func setMail(_ mail: MailState?, for id: SessionKey) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].mail = mail
        rebucket()
    }

    func resolve(_ request: RequestID, in id: SessionKey) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].openRequests.removeAll { $0 == request }
        if sessions[index].openRequests.isEmpty && sessions[index].status == .waiting {
            sessions[index].status = .working
            sessions[index].statusAt = Date.now.timeIntervalSince1970
        }
        rebucket()
    }
}

enum RequestOutcome: Hashable {
    case allowed, denied, answered(String), approvedPlan(acceptEdits: Bool)
    case allowedSwitching(PermissionMode)
    case elsewhere(String)

    var isElsewhere: Bool { if case .elsewhere = self { true } else { false } }

    var line: String {
        switch self {
        case .allowed: "Allowed"
        case .denied: "Denied"
        case .answered(let summary): "Answered · \(summary)"
        case .elsewhere(let line): line
        case .approvedPlan(let acceptEdits): acceptEdits ? "Approved the plan · edits won't ask" : "Approved the plan"
        case .allowedSwitching(let mode): mode == .acceptEdits ? "Allowed · edits won't ask" : "Allowed · \(mode.title)"
        }
    }
}

@Observable
final class RequestsStore {
    nonisolated deinit {}

    private(set) var requests: [RequestID: RemoteRequest]
    /// Called once per answer, after the request leaves the open list.
    @ObservationIgnored var onResolve: ((RemoteRequest, RequestOutcome) -> Void)?
    @ObservationIgnored var onAnswer: ((RemoteRequest, RemoteAnswer, PermissionMode?, String?) -> Void)?

    enum Standing: Equatable {
        case open
        case closed(why: String?)
    }

    /// Asks the Mac itself whether a request is still open, rather than the list as this phone last heard it.
    @ObservationIgnored var onCheck: ((RequestID) async throws -> Standing)?

    init(_ requests: [RemoteRequest]) {
        self.requests = Dictionary(uniqueKeysWithValues: requests.map { ($0.id, $0) })
    }

    func request(_ id: RequestID) -> RemoteRequest? { requests[id] }

    /// The Mac's open requests, less those with an answer still in the outbox. One that leaves
    /// without an answer from this phone folds with what `settled` says happened to it; one the Mac
    /// gave no reason for (it restarted, say) just goes.
    func replace(_ open: [RequestID: RemoteRequest], settled: (RequestID) -> String? = { _ in nil }) {
        guard requests != open else { return }
        let gone = requests.values.filter { open[$0.id] == nil }.sorted { $0.arrivedAt < $1.arrivedAt }
        requests = open
        DeliveredRequests.clear(gone.map(\.id))
        for request in gone {
            if let line = settled(request.id) { onResolve?(request, .elsewhere(line)) }
        }
    }

    var open: [RemoteRequest] { requests.values.sorted { $0.arrivedAt < $1.arrivedAt } }

    func answer(_ id: RequestID, _ answer: RemoteAnswer, mode: PermissionMode? = nil, confirm: String? = nil) {
        guard !DeviceKeys.appLocked, let request = requests.removeValue(forKey: id) else { return }
        DeliveredRequests.clear([id])
        onAnswer?(request, answer, mode, confirm)
        let outcome: RequestOutcome = switch answer {
        case .allow: mode.map(RequestOutcome.allowedSwitching) ?? .allowed
        case .always: .allowed
        case .approvePlan(let acceptEdits): .approvedPlan(acceptEdits: acceptEdits)
        case .deny, .terminal: .denied
        case .answers(let answers): .answered(answers.flatMap { $0.picked.map(IslandQuestion.Option.titleOf) + ($0.other.map { [$0] } ?? []) }
            .joined(separator: ", "))
        }
        onResolve?(request, outcome)
    }
}

extension IslandQuestion.Option {
    static func titleOf(_ label: String) -> String { IslandQuestion.Option(label: label, description: nil).title }
}

@Observable
final class TranscriptStore {
    nonisolated deinit {}

    private(set) var messages: [SessionKey: [TranscriptMessage]]
    private(set) var earlier: [SessionKey: Int]
    private(set) var answered: [SessionKey: [AnsweredRequest]] = [:]
    /// By session, the answered request a notification opened, for its page to scroll to once.
    var sought: [SessionKey: AskedStep] = [:]

    struct AnsweredRequest: Hashable, Identifiable {
        let request: RemoteRequest
        var outcome: RequestOutcome
        var delivery: Delivery = .delivered
        var id: RequestID { request.id }
    }

    enum Delivery: Hashable {
        case sending, delivered, answeredElsewhere
        /// 409 `outcome_unknown`: it may or may not have reached the Mac; Retry sends it again.
        case unknown
        case gone
        case failed(String)
    }

    /// Messages the Mac cut at 6,000 characters (`textTruncated`), fetched whole, by session and seq. One counts only
    /// while the same entry (uuid) holds that seq.
    private(set) var whole: [SessionKey: [Int: TranscriptMessage]] = [:]
    private(set) var wholeLoads: [String: WholeLoad] = [:]

    enum WholeLoad: Hashable { case loading, failed }

    /// By session, the steps an opening page left out (`TranscriptItem.unloaded`) being paged in, or that failed to.
    private(set) var stepLoads: [SessionKey: WholeLoad] = [:]
    @ObservationIgnored private var stepsWanted: [SessionKey: Int] = [:]

    private(set) var loadFailures: Set<SessionKey> = []

    /// Where the Mac's view of each open session stood at the last row held (`TranscriptWindow.after`), kept with the rows so the
    /// next open asks for what came after them and nothing more.
    nonisolated struct ResumePoint: Codable, Equatable, Sendable {
        let generation: String
        let before: Cursor?
        let after: Cursor
    }

    @ObservationIgnored var resume: [SessionKey: ResumePoint] = [:]

    func loadFailed(_ failed: Bool, for session: SessionKey) {
        if failed { loadFailures.insert(session) } else { loadFailures.remove(session) }
    }

    @ObservationIgnored var onLoadEarlier: ((SessionKey) -> Void)?
    /// Pages in a session's left-out steps through the given seq (`TranscriptFeed.loadSteps`).
    @ObservationIgnored var onLoadSteps: ((SessionKey, Int) async throws -> Void)?
    @ObservationIgnored var onLoadWhole: ((SessionKey, Int) async throws -> TranscriptMessage)?
    @ObservationIgnored var onRetry: ((AnsweredRequest) -> Void)?

    init(_ messages: [SessionKey: [TranscriptMessage]], earlier: [SessionKey: Int] = [:]) {
        self.messages = messages; self.earlier = earlier
    }

    /// A transcript window from the Mac. Sequence numbers start at 0, so the first loaded message's
    /// `seq` counts what's earlier. A sent turn the Mac now shows leaves `outgoing`.
    func set(_ list: [TranscriptMessage], hasEarlier: Bool, for session: SessionKey) {
        if messages[session] != list { messages[session] = list }
        let count = hasEarlier ? max(list.first?.seq ?? 1, 1) : 0
        if earlier[session] != count { earlier[session] = count }
        settleOutgoing(session)
    }

    func record(_ outcome: RequestOutcome, for request: RemoteRequest, in session: SessionKey) {
        let delivery: Delivery = onRetry == nil || outcome.isElsewhere ? .delivered : .sending
        let row = AnsweredRequest(request: request, outcome: outcome, delivery: delivery)
        if let index = answered[session]?.firstIndex(where: { $0.id == request.id }) {
            answered[session]?[index] = row
        } else {
            answered[session, default: []].append(row)
        }
    }

    /// `macLine` is what the Mac says settled the request; it replaces this phone's own outcome when the phone's answer didn't win.
    func deliver(_ request: RequestID, in session: SessionKey, _ delivery: Delivery, macLine: String? = nil) {
        guard let index = answered[session]?.firstIndex(where: { $0.id == request }) else { return }
        if delivery == .answeredElsewhere, let macLine { answered[session]?[index].outcome = .elsewhere(macLine) }
        guard answered[session]?[index].delivery != delivery else { return }
        answered[session]?[index].delivery = delivery
    }

    func text(_ message: TranscriptMessage, in session: SessionKey) -> String? {
        guard message.textTruncated, let full = whole[session]?[message.seq], full.uuid == message.uuid else { return message.shownText }
        return full.shownText
    }

    func text(_ end: TurnEnd, in session: SessionKey) -> String { text(end.message, in: session) ?? "" }

    func wholeMessages(_ session: SessionKey) -> [TranscriptMessage] {
        (messages[session] ?? []).map { message in
            whole[session]?[message.seq].flatMap { $0.uuid == message.uuid ? $0 : nil } ?? message
        }
    }

    func isCut(_ message: TranscriptMessage, in session: SessionKey) -> Bool {
        message.textTruncated && whole[session]?[message.seq]?.uuid != message.uuid
    }

    func wholeLoad(_ message: TranscriptMessage, in session: SessionKey) -> WholeLoad? { wholeLoads["\(session):\(message.seq)"] }

    func loadWhole(_ message: TranscriptMessage, in session: SessionKey, again: Bool = false) {
        let key = "\(session):\(message.seq)"
        guard isCut(message, in: session), let onLoadWhole, wholeLoads[key] == nil || (again && wholeLoads[key] == .failed) else { return }
        wholeLoads[key] = .loading
        Task { @MainActor in
            do {
                let full = try await onLoadWhole(session, message.seq)
                guard full.uuid == message.uuid, !full.textTruncated else { throw URLError(.cannotParseResponse) }
                whole[session, default: [:]][message.seq] = full
                wholeLoads[key] = nil
            } catch {
                wholeLoads[key] = .failed
            }
        }
    }

    func loadEarlier(_ session: SessionKey) {
        if let onLoadEarlier { onLoadEarlier(session) } else { earlier[session] = 0 }
    }

    /// One load at a time for a session; a row that asks meanwhile is served after it, as far as the earliest asked.
    func loadSteps(_ session: SessionKey, through seq: Int, again: Bool = false) {
        guard let onLoadSteps else { return }
        stepsWanted[session] = min(stepsWanted[session] ?? .max, seq)
        guard stepLoads[session] == nil || (again && stepLoads[session] == .failed) else { return }
        stepLoads[session] = .loading
        Task { @MainActor in
            while let wanted = stepsWanted.removeValue(forKey: session) {
                do {
                    try await onLoadSteps(session, wanted)
                } catch {
                    stepsWanted[session] = min(stepsWanted[session] ?? .max, wanted)
                    stepLoads[session] = .failed
                    return
                }
            }
            stepLoads[session] = nil
        }
    }

    var outgoing: [SessionKey: [Outgoing]] = [:]
    /// Outgoing turn IDs currently held locally before ever reaching the outbox (observed by `OutgoingBubble` menus).
    var heldTurns: Set<String> = []
    var unsent: [SessionKey: Unsent] = [:]
    /// A queued message being edited in a session's composer, kept here so leaving the session doesn't end the edit.
    var editing: [SessionKey: Editing] = [:]
    var drafts: [SessionKey: String] = [:] {
        didSet { if drafts != oldValue { onDraftsChanged?() } }
    }
    @ObservationIgnored var onDraftsChanged: (() -> Void)?
    var notices: [SessionKey: String] = [:]
    @ObservationIgnored var photosBack: ((_ photos: [(turn: String, ids: [String])], _ session: SessionKey) -> Void)?
    var firstPrompts: [String: Outgoing] = [:]
    var carried: [String: SessionKey] = [:]
    var waitingReplies: [String: Outgoing] = [:]
    @ObservationIgnored var shownAway: [SessionKey: [Outgoing]] = [:]
    /// User turns that already settled one, by uuid: one user turn is one message, so two "yes" need two. The transcript's
    /// rather than a bubble's, since it outlives the bubble it settled.
    @ObservationIgnored var settledBy: [SessionKey: Set<String>] = [:]
    /// By session and user turn uuid, the sent message whose bubble that turn took the place of.
    var echoed: [SessionKey: [String: String]] = [:]
    /// By session, each reply a stop's give-back is typed ahead of (`carryGroup`), and when that stop was answered.
    @ObservationIgnored var carryHeads: [SessionKey: [String: Date]] = [:]
    /// The clock bubbles are placed and carries marked by: a test sets its own, so nothing it checks depends on when it ran.
    @ObservationIgnored var now: () -> Date = { .now }
}

@Observable
final class AccountsStore {
    nonisolated deinit {}

    private(set) var accounts: [RemoteAccount]
    private(set) var autopilot: [AutopilotDecision]

    init(_ accounts: [RemoteAccount], autopilot: [AutopilotDecision] = []) {
        self.accounts = accounts; self.autopilot = autopilot
    }

    func replace(_ accounts: [RemoteAccount]) {
        let sorted = accounts.sorted { ($0.active ? 0 : 1, $0.name) < ($1.active ? 0 : 1, $1.name) }
        if self.accounts != sorted { self.accounts = sorted }
    }

    var inUse: RemoteAccount? { accounts.first { $0.active && $0.provider == .claude } ?? accounts.first { $0.active } }

    var updated: Date? { accounts.compactMap(\.readAt).max().map(Date.init(timeIntervalSince1970:)) }

    /// The window with least left, as the Accounts tab picks it: a model's own week counts only while Autopilot follows
    /// that model, since the account still has room for the others.
    func tightest(_ account: RemoteAccount, now: Date = .now, fableMode: Bool = false) -> UsageWindow? {
        let windows = account.usage?.windows ?? []
        let counted = windows.filter { LimitReading.counts($0.id, fableMode: fableMode) }
        return (counted.isEmpty ? windows : counted).max { $0.used(at: now.timeIntervalSince1970) < $1.used(at: now.timeIntervalSince1970) }
    }
}

@Observable
final class HistoryStore {
    nonisolated deinit {}

    private(set) var past: [PastSession]
    var pinned: Set<String> = []

    init(_ past: [PastSession]) { self.past = past.sorted { ($0.lastAt ?? 0) > ($1.lastAt ?? 0) } }

    func search(_ query: String) -> [PastSession] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return past }
        return past.filter { [$0.title, $0.project, $0.snippet ?? ""].contains { $0.localizedCaseInsensitiveContains(query) } }
    }
}

extension DroppedReply.Reason {
    var unsentReason: String {
        switch self {
        case .cannotWait: "This session couldn't take it when its turn ended."
        case .outranked: "This session needs Face ID for it now."
        case .oldQueue: "Side A updated before it could be sent."
        default: "This session ended before it could be sent."
        }
    }
}
