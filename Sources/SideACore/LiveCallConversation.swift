import Foundation

/// What has been said on the call, from the transcripts the control socket hears: the caller's words and the voice's,
/// turn by turn. A client delegation names no task, so this is what its delegate reads to know what was asked.
public struct LiveCallConversation: Sendable, Equatable {
    public enum Speaker: String, Sendable { case user, voice }

    public struct Turn: Sendable, Equatable {
        public let speaker: Speaker
        public var text: String
        public init(speaker: Speaker, text: String) { self.speaker = speaker; self.text = text }
    }

    public static let kept = 40
    /// Characters of the call a delegate is shown, newest first.
    public static let budget = 3_000

    public private(set) var turns: [Turn] = []
    /// The `start_ms` of the newest piece of the caller's words: a delegation at or before it has its words here.
    public private(set) var heardThrough = -1

    public init() {}

    public mutating func heard(_ piece: String, at: Int?) {
        append(.user, piece)
        if let at { heardThrough = max(heardThrough, at) }
    }

    public mutating func said(_ piece: String) { append(.voice, piece) }

    private mutating func append(_ speaker: Speaker, _ piece: String) {
        guard !piece.isEmpty else { return }
        if let last = turns.last, last.speaker == speaker {
            turns[turns.count - 1].text += piece
        } else {
            turns.append(Turn(speaker: speaker, text: piece))
            if turns.count > Self.kept { turns.removeFirst(turns.count - Self.kept) }
        }
    }

    /// Whether the caller's words up to a delegation's offset have arrived. The API sends the last piece just before the
    /// delegation, so this is a guard against a reorder, not something to wait long for.
    public func covers(_ offset: Int?) -> Bool { offset.map { heardThrough >= $0 } ?? true }

    /// The caller's newest turn.
    public var latest: String? {
        turns.last { $0.speaker == .user }.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// One quoted line per turn, oldest first, keeping the newest within `budget`.
    public func quoted(budget: Int = budget) -> String {
        var lines: [String] = []
        var used = 0
        for turn in turns.reversed() {
            let words = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { continue }
            let line = "\(turn.speaker.rawValue): \(LiveCallDigest.quote(words, limit: 600))"
            guard used + line.count + 1 <= budget else { break }
            lines.append(line)
            used += line.count + 1
        }
        return lines.reversed().joined(separator: "\n")
    }
}
