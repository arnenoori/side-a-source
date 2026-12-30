@testable import SideACore
import Testing

private struct Account: Hashable {
    var now = 1.0
    /// The error a session reported: when, whether it is about this account, and whether that is known.
    var at: Double?, mine = false, unsure = false
    var readAt = 0.0, askedAt: Double?, reading = false, canAsk = true
    /// Called full on the error's word, and whether asking had failed first.
    var called = false, unanswered = false
}

private enum Event: CaseIterable { case ownProven, ownUnsure, notOurs, look, answer, noAnswer, blocked, unblocked }

private func after(_ event: Event, _ state: Account) -> Account? {
    var next = state
    next.now += 1
    switch event {
    case .ownProven, .ownUnsure, .notOurs:
        guard state.at == nil else { return nil }
        next.at = next.now; next.mine = event != .notOurs; next.unsure = event != .ownProven
    case .look:
        guard let at = state.at else { return nil }
        switch LimitStep.next(at: at, unsure: state.unsure, readAt: state.readAt, askedAt: state.askedAt, reading: state.reading, canAsk: state.canAsk) {
        case .ignore: break
        case .take: next.called = true; next.readAt = at
        case .ask where !state.reading: next.reading = true; next.askedAt = next.now
        case .ask: break
        }
    case .answer, .noAnswer:
        guard state.reading, let asked = state.askedAt else { return nil }
        next.reading = false
        if event == .answer { next.readAt = max(asked, state.readAt); next.called = false } else if asked >= state.at ?? .infinity { next.unanswered = true }
    case .blocked: next.canAsk = false
    case .unblocked: next.canAsk = true
    }
    return next.now > 9 ? nil : next
}

@Test func anUnsureLimitIsBelievedOnlyWhenTheAccountCannotBeRead() {
    var believed = 0
    let states = StateExplorer.bfs(Account(), key: { $0 }, events: Event.allCases) { state, event, trace in
        guard let next = after(event, state) else { return nil }
        if next.called, !state.called {
            believed += 1
            #expect(!next.unsure || next.unanswered || !state.canAsk, trace)
        }
        // A real limit is never lost: however the read ends, two more looks settle it.
        if next.mine, let at = next.at, !next.called, next.readAt < at {
            var last = next
            for event in [Event.look, .noAnswer, .look] { last = after(event, last) ?? last }
            #expect(last.called || last.now >= 9, trace)
        }
        return next
    }
    #expect(states > 1000 && believed > 0)
}
