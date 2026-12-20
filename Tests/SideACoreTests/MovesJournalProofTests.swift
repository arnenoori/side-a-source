import Foundation
@testable import SideACore
import Testing

private struct Handover {
    enum Event: CaseIterable { case prepare, stop, offer, stage, acknowledge, commit, started, failed, abort, recover }

    var journals: [MoveJournal]
    var running: Set<Int> = [0]
    var leg = 0
    var askedToStart = false
    let limit: Int

    init(nodes: Int) {
        journals = Array(repeating: MoveJournal(), count: nodes)
        limit = nodes - 1
    }

    var id: String { "move-\(leg)" }
    var at: Double { Double(leg + 1) }

    func entry(_ role: MoveJournal.Role, _ step: MoveJournal.Step) -> MoveJournal.Entry {
        let peer = role == .source ? leg + 1 : leg
        return .init(id: id, role: role, session: "s1", agent: "claude", peer: "\(peer)", peerName: "Mac \(peer)", step: step, at: at)
    }

    /// Dropped messages are omitted transitions. A delayed or retried message
    /// can be delivered at any later state, subject to having been sent.
    mutating func step(_ event: Event, _ trace: Comment) {
        guard leg < limit else { return }
        let source = leg, peer = leg + 1
        let before = journals[source][id]?.step
        let status = journals[peer].status(id)
        switch event {
        case .prepare where before == nil && running.contains(source):
            journals[source].begin(entry(.source, .prepared))
        case .stop:
            if journals[source].advance(id, to: .held, at: at) { running.remove(source) }
        case .offer where [.held, .sent, .committing, .unknown, .returned, .away].contains(before):
            _ = journals[peer].receive(entry(.destination, .staging))
        case .stage:
            _ = journals[peer].staged(id, folder: "/landed", name: "sa-alex", at: at)
        case .acknowledge where status == .staged:
            journals[source].advance(id, to: .sent, at: at)
            if journals[source].advance(id, to: .committing, at: at) { askedToStart = true }
        case .commit where askedToStart:
            let verdict = journals[peer].commit(id, at: at)
            #expect(verdict == .start ? status == .staged : status != .staged, trace)
            if status == .live { #expect(verdict == .alreadyLive, trace) }
            if status == .starting { #expect(verdict == .starting, trace) }
        case .started:
            if journals[peer].started(id, at: at) { running.insert(peer) }
        case .failed where status == .starting:
            journals[peer].failed(id, at: at)
        case .abort where before != nil:
            let result = journals[peer].abort(id, session: "s1", agent: "claude", peer: "\(source)", peerName: "Mac \(source)", at: at)
            if status == .live { #expect(!result.dropped && result.status == .live, trace) }
        case .recover:
            recover(source: source, peer: peer)
        default:
            break
        }
        #expect(running.count <= 1, trace)
        if [.returned, .away].contains(before) { #expect(journals[source][id]?.step == before, trace) }
        if before == .away && event == .recover && peer < limit {
            if source > 0 { journals[source].ended("move-\(source - 1)", at: at) }
            leg += 1
            askedToStart = false
        }
    }

    private mutating func recover(source: Int, peer: Int) {
        switch journals[source].recovery(id) {
        case .rollBack:
            journals[source].returned(id, at: at)
            running.insert(source)
        case .ask:
            var status = journals[peer].status(id)
            if [.none, .staging, .staged].contains(status) {
                status = journals[peer].abort(id, session: "s1", agent: "claude", peer: "\(source)", peerName: "Mac \(source)", at: at).status
            }
            if journals[source].settle(id, peerSays: status, at: at) { running.insert(source) }
        case .nothing:
            break
        }
    }
}

@Test(arguments: [2, 3])
func movesRemainExclusiveAndRecoverWithDelivery(nodes: Int) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let visited = try StateExplorer.bfs(Handover(nodes: nodes), key: { state in
        // Encode the journals by sorted keys and the modeled process set in order.
        let journal = Result { try encoder.encode(state.journals) }
        switch journal {
        case .success(let data): return "\(state.leg):\(state.askedToStart):\(state.running.sorted()):\(data.base64EncodedString())"
        case .failure(let error): Issue.record(error); return ""
        }
    }, events: Handover.Event.allCases) { state, event, trace in
        var next = state
        next.step(event, trace)
        var repaired = next
        // Fair suffix: any admitted start completes, then its status reaches the source.
        repaired.step(.started, trace)
        repaired.step(.recover, trace)
        try #require(repaired.running.count == 1, trace)
        if nodes == 3 && next.leg == 1 {
            #expect(next.journals[1].status("move-0") == .live, trace)
        }
        return next
    }
    #expect(visited > nodes * 10)
}

@Test func corruptJournalDoesNotDecodeAsAnEmptyJournal() {
    let corrupt = Data("{incomplete".utf8)
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(MoveJournal.self, from: corrupt)
    }
}

@Test func journalStepsOnlyAdvanceAlongTheirRoleGraph() {
    let source: [MoveJournal.Step] = [.prepared, .held, .sent, .committing, .unknown, .away, .returned]
    let destination: [MoveJournal.Step] = [.staging, .staged, .starting, .live, .gone, .discarded]
    let sourcePaths: [[MoveJournal.Step]] = [
        [.prepared, .held, .sent, .committing, .unknown, .away, .returned],
        [.committing, .away],
        [.prepared, .returned], [.held, .returned], [.sent, .returned], [.committing, .returned], [.unknown, .returned],
    ]
    let destinationPaths: [[MoveJournal.Step]] = [
        [.staging, .staged, .starting, .live, .gone],
        [.staging, .discarded], [.staged, .discarded], [.starting, .discarded],
    ]
    for (role, steps, paths) in [(MoveJournal.Role.source, source, sourcePaths), (.destination, destination, destinationPaths)] {
        for from in steps {
            for to in source + destination {
                var journal = MoveJournal()
                journal.begin(.init(id: "m1", role: role, session: "s1", agent: "claude", peer: "alex", peerName: "Mac", step: from, at: 0))
                let allowed = paths.contains { zip($0, $0.dropFirst()).contains { $0 == from && $1 == to } }
                let changed = journal.advance("m1", to: to, at: 1)
                #expect(changed == allowed && journal["m1"]?.step == (allowed ? to : from), "\(role): \(from) → \(to)")
            }
        }
    }
}
