import Testing

struct SplitMix64: RandomNumberGenerator {
    var seed: UInt64

    mutating func next() -> UInt64 {
        seed &+= 0x9E3779B97F4A7C15
        var value = seed
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }

    mutating func index(_ count: Int) -> Int {
        Int(next() % UInt64(count))
    }
}

enum StateExplorer {
    /// Check each edge, including edges to states already visited. The key must
    /// retain every variable that can affect an assertion or a future transition.
    static func bfs<State, Key: Hashable, Event>(
        _ initial: State, key: (State) -> Key, events: [Event],
        step: (State, Event, Comment) throws -> State?
    ) rethrows -> Int {
        var queue: [(State, [Event])] = [(initial, [])]
        var seen: Set<Key> = [key(initial)]
        var cursor = 0
        while cursor < queue.count {
            let (state, path) = queue[cursor]
            cursor += 1
            for event in events {
                let trace = path + [event]
                let context = Comment(rawValue: "BFS: \(trace)")
                if let next = try step(state, event, context), seen.insert(key(next)).inserted {
                    queue.append((next, trace))
                }
            }
        }
        return seen.count
    }

    static func fuzz<State, Event>(
        _ initial: () -> State, seeds: [UInt64], steps: Int,
        event: (inout SplitMix64) -> Event,
        step: (inout State, Event, Comment) throws -> Void
    ) rethrows {
        for seed in seeds {
            var rng = SplitMix64(seed: seed)
            var state = initial()
            for index in 0..<steps {
                let input = event(&rng)
                try step(&state, input, Comment(rawValue: "seed \(seed), step \(index): \(input)"))
            }
        }
    }
}
