import Foundation
import SideAProtocol
import SideARemoteShared

/// A request answered from its session row stays where it was for a beat, its buttons turned into the answer on its way
/// and then, once the Mac has it, what was sent: the row under it doesn't slide up into a thumb still on the glass, and a
/// second tap lands on the answer, not on the next request. The row goes once the result has shown; one that couldn't be
/// sent says so, with Retry, for a while longer, then gives way to the request's own buttons if the Mac still asks.
struct AnswerHold: Equatable {
    /// The row as it was answered, so it keeps its section, its words and its height while held.
    let row: RemoteSession
    let request: RemoteRequest
    let answer: RemoteAnswer
    let mode: PermissionMode?
    /// When it was answered, or last retried.
    var since: Date
    /// When the Mac confirmed it: the result shows from then, never before.
    var confirmedAt: Date?

    enum Shown: Equatable {
        /// On its way, or waiting in the outbox for the Mac to come back: nothing to claim yet.
        case sending
        case allowed, denied, notSent
        /// Settled before this answer reached the Mac, as the Mac tells it: "Denied on Mac".
        case elsewhere(String)
    }

    /// The result shows at least this long once confirmed.
    static let shows: TimeInterval = 0.8
    /// An answer the Mac usually confirms sooner than this shows no "on its way" at all, only its result.
    static let quiet: TimeInterval = 0.15
    /// Still on its way after this long with the Mac live, the answer lets its row go: the session's page says how it
    /// went. While the Mac is away the answer waits in the outbox, and the row with it.
    static let sending: TimeInterval = 15
    /// "Not Sent" stays this long, then the row is whatever the Mac says it is again.
    static let unsent: TimeInterval = 8
    /// After the rows move, Allow and Deny wait for the list's move (`Motion.move`) and 600 ms more before a tap counts:
    /// long enough that a slow second tap where the first one landed can't take the next row's Allow.
    static let settle: TimeInterval = 0.45 + 0.6

    var allows: Bool {
        switch answer {
        case .deny, .terminal: false
        default: true
        }
    }

    func shown(_ answered: TranscriptStore.AnsweredRequest?) -> Shown {
        switch answered?.delivery {
        case .failed?, .unknown?: return .notSent
        case .answeredElsewhere?:
            if case .elsewhere(let line)? = answered?.outcome { return .elsewhere(line) }
            return .elsewhere("Answered elsewhere")
        case .sending?, nil: if confirmedAt == nil { return .sending }
        default: break
        }
        return allows ? .allowed : .denied
    }

    /// The Mac has the answer: it said so, or it settled the request itself.
    static func confirms(_ delivery: TranscriptStore.Delivery?) -> Bool {
        switch delivery {
        case .delivered?, .answeredElsewhere?, .gone?: true
        default: false
        }
    }

    /// When the row may go, by how its answer is going; nil while it waits for a Mac that isn't live.
    func ends(_ delivery: TranscriptStore.Delivery?, macLive: Bool = true) -> Date? {
        if let confirmedAt { return confirmedAt.addingTimeInterval(Self.shows) }
        switch delivery {
        case .failed?, .unknown?: return since.addingTimeInterval(Self.unsent)
        default: return macLive ? since.addingTimeInterval(Self.sending) : nil
        }
    }

    /// Whether a tap on a row's Allow or Deny at `now` counts, the rows having last moved at `movedAt`.
    static func settled(movedAt: Date?, now: Date) -> Bool {
        guard let movedAt else { return true }
        return now.timeIntervalSince(movedAt) >= settle
    }
}

extension AppModel {
    /// Answers a request from its session row and holds the row (`AnswerHold`). False, and nothing sent, while the rows
    /// are still settling from a move (`movedAt`, the latest of every list on screen; this Mac's own counts too), or once
    /// the request is no longer open.
    @discardableResult
    func answerFromRow(_ request: RemoteRequest, _ answer: RemoteAnswer, mode: PermissionMode? = nil, movedAt: Date? = nil,
                       now: Date = .now) -> Bool {
        let moved = [movedAt, sessions.movedAt].compactMap { $0 }.max()
        guard AnswerHold.settled(movedAt: moved, now: now) else {
            let ago = moved.map { now.timeIntervalSince($0) } ?? 0
            RemoteLog.log(.app, "row answer ignored: the rows moved \(ago.formatted(.number.precision(.fractionLength(2)))) s ago")
            return false
        }
        guard requests.request(request.id) != nil else { return false }
        guard let id = request.sessionID, let row = sessions.session(id), sessions.held[id] == nil else {
            requests.answer(request.id, answer, mode: mode)
            return requests.request(request.id) == nil
        }
        sessions.held[id] = AnswerHold(row: row, request: request, answer: answer, mode: mode, since: now)
        requests.answer(request.id, answer, mode: mode)
        // Refused here (the app locked): nothing was sent, so nothing holds.
        guard requests.request(request.id) == nil else {
            sessions.held[id] = nil
            return false
        }
        // An answer the Mac took at once (or the demo's) shows its result from the start.
        settleHolds(now: now)
        watchHold(id, since: now)
        return true
    }

    func answered(_ hold: AnswerHold) -> TranscriptStore.AnsweredRequest? {
        guard let id = hold.request.sessionID else { return nil }
        return transcripts.answered[id]?.first { $0.id == hold.request.id }
    }

    func shown(_ hold: AnswerHold) -> AnswerHold.Shown { hold.shown(answered(hold)) }

    /// Retry sends what may not have arrived again; one the Mac refused is sent again only while the Mac still asks.
    func canRetry(_ hold: AnswerHold) -> Bool {
        switch answered(hold)?.delivery {
        case .unknown?: transcripts.onRetry != nil
        case .failed?: requests.request(hold.request.id) != nil
        default: false
        }
    }

    func retryHeld(_ session: SessionKey, now: Date = .now) {
        guard var hold = sessions.held[session], canRetry(hold), let answered = answered(hold) else { return }
        hold.since = now
        hold.confirmedAt = nil
        sessions.held[session] = hold
        if answered.delivery == .unknown {
            transcripts.onRetry?(answered)
        } else {
            requests.answer(hold.request.id, hold.answer, mode: hold.mode)
        }
        settleHolds(now: now)
        watchHold(session, since: now)
    }

    /// Notes each answer the Mac has confirmed, and lets go of every row whose time is up or whose session has gone. The
    /// soonest one still held ends, if any; one waiting on a Mac that isn't live is looked at again shortly.
    @discardableResult
    func settleHolds(now: Date = .now) -> Date? {
        var next: Date?
        for (id, var hold) in sessions.held {
            guard let live = sessions.session(id) else {
                sessions.held[id] = nil
                continue
            }
            let delivery = answered(hold)?.delivery
            // Its session asking something new means the Mac took this answer, whatever the outbox has heard.
            let superseded = live.openRequests.contains { $0 != hold.request.id } && (delivery == nil || delivery == .sending)
            if hold.confirmedAt == nil, AnswerHold.confirms(delivery) || superseded {
                hold.confirmedAt = now
                sessions.held[id] = hold
            }
            let end = hold.ends(delivery, macLive: mac.shown == .live) ?? now.addingTimeInterval(0.5)
            if end <= now { Motion.moving { sessions.held[id] = nil } } else { next = min(next ?? end, end) }
        }
        return next
    }

    /// Looks often while the hold lasts: an answer that lands lets the row go at `shows`, one that fails keeps it.
    private func watchHold(_ session: SessionKey, since: Date) {
        Task { @MainActor [weak self] in
            while let self, self.sessions.held[session]?.since == since, let next = self.settleHolds() {
                try? await Task.sleep(for: .seconds(min(max(next.timeIntervalSinceNow, 0.02), 0.1)))
            }
        }
    }
}

extension SessionsStore {
    /// The row's identity in the list: its own, and new each time a hold lets it go (`released`).
    func listID(_ session: RemoteSession) -> String {
        released[session.id].map { "\(session.rowID)#\($0)" } ?? session.rowID
    }
}

extension AppModel {
    /// What the tab's badge counts: the requests open, and those answered from a row still held there, so the badge and
    /// the Needs you header agree until the row goes.
    var waitingCount: Int {
        requests.open.count + sessions.held.values.filter { requests.request($0.request.id) == nil }.count
    }
}
