import Foundation
import SideAProtocol
import Testing
#if canImport(Network)
import Network

private enum MuxInput: CaseIterable {
    case open, grant, overflow, finish, reset, drop

    func apply(to mux: TunnelMux, id: UInt32) {
        switch self {
        case .open: mux.received(TunnelFrame(.open, id))
        case .grant: mux.received(.credit(id, 65_536))
        case .overflow: mux.received(TunnelFrame(.data, id, Data(repeating: 1, count: 9)))
        case .finish: mux.received(TunnelFrame(.fin, id))
        case .reset: mux.received(TunnelFrame(.reset, id))
        case .drop: mux.drop { $0 == id }
        }
    }

    func expected(attached: Bool) -> (live: Bool, frame: TunnelFrame.Kind?) {
        switch self {
        case .open: return (attached, nil)
        case .grant: return (attached, attached ? nil : .reset)
        case .overflow: return (false, .reset)
        case .finish: return (false, attached ? .fin : nil)
        case .reset, .drop: return (false, nil)
        }
    }
}

private final class MuxOutput: @unchecked Sendable {
    var frames: [TunnelFrame] = []
}

@Test func everyMuxEdgeClosesOrPreservesExactlyItsOwnStream() {
    let queue = DispatchQueue(label: "mux.proof")
    let ids: [UInt32] = [1, 257]
    var traces: [[MuxEdge]] = [[]]
    var visited: Set<Set<UInt32>> = [Set(ids)]
    var index = 0
    while index < traces.count {
        let prefix = traces[index]
        index += 1
        for input in MuxInput.allCases {
            for target in ids {
                let trace = prefix + [MuxEdge(input: input, id: target)]
                let live = queue.sync { exerciseMux(trace, ids: ids, queue: queue) }
                if visited.insert(live).inserted { traces.append(trace) }
            }
        }
    }
    #expect(visited.contains([]))
}

private struct MuxEdge { let input: MuxInput; let id: UInt32 }

private func exerciseMux(_ trace: [MuxEdge], ids: [UInt32], queue: DispatchQueue) -> Set<UInt32> {
    var tuning = TunnelMux.Tuning()
    tuning.window = 8
    let output = MuxOutput()
    let mux = TunnelMux(queue: queue, tuning: tuning) { output.frames.append($0) }
    for id in ids {
        mux.attach(id, NWConnection(host: "127.0.0.1", port: .any, using: .tcp), initial: Data(repeating: 2, count: 8))
    }
    defer { mux.drop() }
    #expect(output.frames.map(\.kind) == [.data, .data])
    #expect(output.frames.allSatisfy { $0.payload.count == 8 && TunnelFrame($0.encoded)?.encoded == $0.encoded })
    var live = Set(ids)
    for edge in trace {
        let id = edge.id
        let input = edge.input
        let before = output.frames.count
        let expected = input.expected(attached: live.contains(id))
        input.apply(to: mux, id: id)
        if !expected.live { live.remove(id) }
        #expect(Set(mux.ids) == live)
        let emitted = Array(output.frames.dropFirst(before))
        #expect(emitted.map(\.kind) == (expected.frame.map { [$0] } ?? []))
        #expect(emitted.allSatisfy { $0.stream == id })
    }
    return live
}
#endif

@Test func creditAndStreamWordsRoundTripAtWindowBoundaries() throws {
    for stream: UInt32 in [0, 1, 255, 256, .max] {
        for amount in [0, 1, 32 << 10, 256 << 10, Int(UInt32.max)] {
            let credit = TunnelFrame.credit(stream, amount)
            let decoded = try #require(TunnelFrame(credit.encoded))
            #expect(decoded.stream == stream && decoded.granted == amount)
        }
    }
}

