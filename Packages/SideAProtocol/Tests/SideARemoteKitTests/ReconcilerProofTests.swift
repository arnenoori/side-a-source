import Foundation
import SideAProtocol
import SideAProtocolFixtures
@testable import SideARemoteKit
import Testing

private enum SequenceInput: CaseIterable {
    case duplicate, next, gap, skip, welcome, snapshot
}

private struct Projection: Hashable {
    var seq = 0
    var waiting = false
}

@Test func reconcilerReachabilityChecksEveryBoundedSequenceEdge() throws {
    let hello = try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired"))
    var initial = Reconciler()
    initial.apply(StateSnapshot(seq: 0, epoch: "you"))
    var queue = [(Projection(), initial)]
    var seen: Set<Projection> = [Projection()]
    var index = 0
    while index < queue.count {
        let (model, live) = queue[index]
        index += 1
        for input in SequenceInput.allCases {
            if model.seq == 4 && (input == .next || input == .skip) { continue }
            var next = live
            let expected = sequenceEdge(input, model, &next, hello: hello)
            #expect(next.state.seq == expected.seq && next.awaitingSnapshot == expected.waiting, "\(input) from \(model)")
            if seen.insert(expected).inserted { queue.append((expected, next)) }
        }
    }
    #expect(seen.count == 10)
}

private func sequenceEdge(_ input: SequenceInput, _ model: Projection, _ value: inout Reconciler, hello: Hello) -> Projection {
    var result = model
    let event = ServerEvent.unknown(type: "proof")
    switch input {
    case .duplicate: #expect(value.receive(seq: model.seq, event) == .ignored)
    case .gap: #expect(value.receive(seq: model.seq + 2, event) == (model.waiting ? .ignored : .gap))
    case .next:
        #expect(value.receive(seq: model.seq + 1, event) == (model.waiting ? .ignored : .applied([])))
        if !model.waiting { result.seq += 1 }
    case .skip:
        #expect(value.undecodable(seq: model.seq + 1) == !model.waiting)
        if !model.waiting { result.seq += 1 }
    case .welcome:
        value.welcomed(Welcome(epoch: "alex", seq: 0, replay: true, hello: hello))
        #expect(value.state.epoch == "you")
        result.waiting = true
    case .snapshot:
        value.apply(StateSnapshot(seq: 0, epoch: "you"))
        result = Projection()
    }
    return result
}

@Test(arguments: [UInt64(7), 197, 1649])
func reconcilerSeededSlicesAndBoundedHistory(seed: UInt64) {
    var rng = ProofRandom(state: seed)
    var value = Reconciler()
    var epoch = "you"
    var accountSeq: Int?
    var requestSeq: Int?
    var resolutions: [String] = []
    var redirects: [String] = []
    value.apply(StateSnapshot(seq: 0, epoch: epoch))
    for step in 1...500 {
        let seq = step + rng.next(3) - 1
        let asked = rng.next(2) == 0 ? epoch : "old"
        let own = rng.next(2) == 0
        switch rng.next(8) {
        case 0:
            epoch = epoch == "you" ? "alex" : "you"
            value.apply(StateSnapshot(seq: step, epoch: epoch))
            (accountSeq, requestSeq) = (nil, nil)
        case 1, 2:
            let accepted = asked == epoch && seq >= max(value.state.seq, accountSeq ?? -1) + (own ? 0 : 1)
            #expect(value.replace(AccountList(accounts: [], seq: seq), asked: asked, own: own) == accepted)
            if accepted { accountSeq = seq }
        case 3:
            let accepted = asked == epoch && seq > max(value.state.seq, requestSeq ?? -1)
            #expect(value.replace(RequestList(requests: [], seq: seq), asked: asked) == accepted)
            if accepted { requestSeq = seq }
        default:
            let id = "s\(step)"
            let next = value.state.seq + 1
            #expect(value.receive(seq: next, .requestResolve(RequestResolution(requestID: id, by: .terminal, at: 1))) == .applied([]))
            #expect(value.receive(seq: next + 1, .sessionRemove(id: id, replacedBy: "latest")) == .applied([]))
            resolutions.append(id)
            redirects.append(id)
        }
        #expect(value.state.epoch == epoch)
        #expect(value.state.sliceSeq[.accounts] == accountSeq && value.state.sliceSeq[.requests] == requestSeq)
        #expect(Set(value.state.resolved.keys) == Set(resolutions.suffix(50)))
        #expect(value.state.replaced == Dictionary(uniqueKeysWithValues: redirects.suffix(50).map { ($0, "latest") }))
    }
    #expect(resolutions.count > 50)
}

@Test func reconcilerProjectsEverySubsetOfPendingAnswersAndAttention() throws {
    let event = try JSONDecoder().decode(ServerEvent.self, from: Fixtures.data("ServerEvent.snapshot"))
    guard case .snapshot(let snap) = event else { Issue.record("Expected snapshot fixture"); return }
    var session = try #require(snap.sessions.first)
    let request = try #require(snap.requests.first)
    let hosted = try #require(snap.hosted.first)
    session.status = .waiting
    for another in [false, true] {
        for pending in [false, true] {
            for unchanged in [false, true] {
                var value = Reconciler()
                value.apply(snap)
                session.openRequests = another ? [request.id, "alex"] : [request.id]
                _ = value.apply(.sessionUpsert(session))
                _ = value.apply(.hostedAttention(HostedAttention(name: hosted.name, kind: .trust, text: "Trust?")))
                value.state.pending = pending ? [.answer(request.id, .deny(message: nil), macID: "you", now: 1)] : []
                value.project()
                #expect((value.state.requests[request.id] != nil) == !pending)
                #expect(value.state.sessions[session.id]?.status == (pending && !another ? .working : .waiting))
                #expect(value.state.sessions[session.id]?.openRequests == session.openRequests.filter { !pending || $0 != request.id })
                value.apply(StateSnapshot(seq: 10, epoch: "you", hosted: unchanged ? [hosted] : []))
                #expect((value.state.attention[hosted.name] != nil) == unchanged)
            }
        }
    }
}

@Test func staleEpochRESTSnapshotAndNilEpochSliceAreRejectedAfterEpochAdvance() throws {
    var recon = Reconciler()
    recon.apply(StateSnapshot(seq: 5, epoch: "e2"))
    let staleE1 = recon.refreshed(StateSnapshot(seq: 100, epoch: "e1"), askedEpoch: "e1")
    #expect(!staleE1 && recon.state.epoch == "e2" && recon.state.seq == 5)
    let staleNil = recon.refreshed(StateSnapshot(seq: 100, epoch: "e1"), askedEpoch: nil)
    #expect(!staleNil && recon.state.epoch == "e2" && recon.state.seq == 5)
    let nilSlice = recon.replace(AccountList(accounts: [], seq: 100), asked: nil)
    #expect(!nilSlice && recon.state.sliceSeq[.accounts] == nil)
    let newerE3 = recon.refreshed(StateSnapshot(seq: 1, epoch: "e3"), askedEpoch: "e2")
    #expect(newerE3 && recon.state.epoch == "e3" && recon.state.seq == 1)

    // While awaiting a REST snapshot for e4@10, stale e3 or regressing e4@9 must be rejected.
    let hello = try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired"))
    recon.welcomed(Welcome(epoch: "e4", seq: 10, replay: false, snapshotOverREST: true, hello: hello))
    #expect(recon.awaitingSnapshot)
    let staleWhileWaiting = recon.refreshed(StateSnapshot(seq: 99, epoch: "e3"), askedEpoch: "e3")
    let regressedWhileWaiting = recon.refreshed(StateSnapshot(seq: 9, epoch: "e4"), askedEpoch: "e3")
    #expect(!staleWhileWaiting && !regressedWhileWaiting && recon.awaitingSnapshot)
    let expectedE4 = recon.refreshed(StateSnapshot(seq: 10, epoch: "e4"), askedEpoch: "e3")
    #expect(expectedE4 && !recon.awaitingSnapshot && recon.state.epoch == "e4" && recon.state.seq == 10)
}

