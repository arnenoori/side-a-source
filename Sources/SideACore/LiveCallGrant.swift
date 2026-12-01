import Foundation
import SideAProtocol

/// A call's hands-free grant (docs/remote/call.md, "Hands-free in a session that runs without asking"): the phone's Face
/// ID at the call's start, signed by its confirm key, for this call and this session only. It lives in the call's memory,
/// is never stored, and ends with the call, when the phone turns it off, or when the session's mode can't be read or no
/// longer runs without asking.
///
/// It doesn't make the voice trustworthy. The session's own output reaches the models, and could talk them into an
/// instruction nobody said; under the grant that one would go without a tap. So the grant covers a proposal only on a
/// turn the caller just finished, with words of their own that reached the Mac in the last `fresh` seconds, and only one
/// proposal per turn: the voice can't send into a silence, on words a minute old, nor chain one instruction after
/// another off a single sentence.
///
/// What it reads, all from the call's control socket, on the call's own audio clock (milliseconds into the call), and
/// when each piece reached the Mac, on its monotonic clock:
/// - the caller's words, `session.input_transcript.delta`, with each piece's `start_ms` and `end_ms`;
/// - the voice's words, `session.output_transcript.delta`, likewise. The API sends no event when the voice starts, stops
///   or is interrupted, so its transcript pieces are taken for its speech;
/// - the end of the caller's turn, `session.delegation.created` and its `offset_ms`: the voice hands what was said to its
///   backend once the caller stops. Only then are that turn's pieces weighed.
///
/// A caller's piece counts for nothing when it reached the Mac more than `fresh` seconds before the hand-over; when the
/// voice spoke after it and before the turn ended (it answered those words itself, so the hand-over isn't about them);
/// or when it was heard while the voice was speaking and the voice went on more than `cutIn` past its start (the voice's
/// own words coming back through the phone's speaker or a TV). Only those: echo of the voice's last second, or of words
/// played after their transcript says they ended, still counts, as does anyone else in the room.
public struct LiveCallGrant: Sendable, Equatable {
    /// Seconds a caller's words stay fresh: from reaching the Mac to the hand-over, and to the proposal. The voice hands
    /// over within a second, Claude decides in under 4 s, and OpenAI's delegated model in up to 6 s more when Claude can't.
    public static let fresh: Double = 15
    /// Milliseconds the voice may go on speaking after the caller starts over it for that still to be the caller cutting in.
    public static let cutIn = 1_000
    /// At most this many pieces held of the caller's turn still going, and of the voice's latest: bounds on what a long
    /// call keeps in memory.
    static let callerKept = 2_000
    static let voiceKept = 400

    struct Piece: Sendable, Equatable {
        let start: Int, end: Int
        /// When it reached the Mac, on the monotonic clock.
        let arrived: Double
    }

    /// The caller's last ended turn.
    struct Turn: Sendable, Equatable {
        /// Its words start after `from` and at or before `through`, on the audio clock.
        let from: Int?, through: Int
        /// When the newest of its words that count reached the Mac; nil while none do.
        var heard: Double?
        /// A proposal went on it.
        var spent = false
    }

    public private(set) var on: Bool
    /// Pieces of the caller's turn still going.
    private var caller: [Piece] = []
    /// The voice's recent pieces, oldest first.
    private var voice: [Piece] = []
    private var turn: Turn?
    /// Every turn so far ended at or before this: a piece that starts here or earlier is late, never the next turn's.
    private var closedThrough: Int?

    public init(on: Bool = false) { self.on = on }

    /// The caller's turn that ended last had words of their own and nothing has gone on it yet: what a proposal needs,
    /// short of time.
    public var armed: Bool { on && turn.map { $0.heard != nil && !$0.spent } == true }

    /// A piece of the caller's words, reaching the Mac at `now` on the monotonic clock. One with no place on the audio clock
    /// can't be weighed, so it counts for nothing.
    public mutating func heard(_ piece: String, start: Int?, end: Int?, at now: Double) {
        caller.removeAll { now - $0.arrived > Self.fresh }
        guard !piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let start else { return }
        let heard = Piece(start: start, end: max(start, end ?? start), arrived: now)
        guard let closedThrough, start <= closedThrough else {
            caller.append(heard)
            if caller.count > Self.callerKept { caller.removeFirst(caller.count - Self.callerKept) }
            return
        }
        // Transcribed after its turn ended: it counts for the last turn if it lies in it and nothing went on it yet.
        guard var ended = turn, !ended.spent, start <= ended.through, start > ended.from ?? .min, counts(heard, before: ended.through) else { return }
        ended.heard = max(ended.heard ?? now, now)
        turn = ended
    }

    /// A piece of the voice's words.
    public mutating func said(_ piece: String, start: Int?, end: Int?) {
        guard !piece.isEmpty, let start else { return }
        voice.append(Piece(start: start, end: max(start, end ?? start), arrived: 0))
        if voice.count > Self.voiceKept { voice.removeFirst(voice.count - Self.voiceKept) }
    }

    /// The caller's turn ended at `offset` on the audio clock (`session.delegation.created`), at `now` on the monotonic clock.
    /// Its words may still be on their way, and count for it when they come. A delegation that adds nothing past the last
    /// turn changes nothing: the voice handing over again is not the caller speaking again.
    public mutating func delegated(offset: Int?, at now: Double) {
        let ends = { (piece: Piece) in offset.map { piece.start <= $0 } ?? true }
        let closed = caller.filter { ends($0) && now - $0.arrived <= Self.fresh }
        caller.removeAll(where: ends)
        guard let through = offset ?? closed.map(\.end).max(), through > closedThrough ?? .min else { return }
        turn = Turn(from: closedThrough, through: through, heard: closed.filter { counts($0, before: through) }.map(\.arrived).max())
        closedThrough = through
    }

    public mutating func end() { on = false }

    /// Whether a proposal of these words, made at `now` on the monotonic clock in a session in this mode, goes without Face
    /// ID: the grant holds, the reply route would lift Face ID for these words under it
    /// (`ConfirmPolicy.reply(_:sessionMode:granted:)`), and the caller's last turn had words of their own that reached the
    /// Mac within `fresh` seconds, and no proposal on it yet.
    public func covers(_ text: String, mode: PermissionMode?, at now: Double) -> Bool {
        let reply = RemoteReply(text: text)
        guard armed, let heard = turn?.heard, now >= heard, now - heard <= Self.fresh, ConfirmPolicy.reply(reply, sessionMode: mode) == .biometric,
              ConfirmPolicy.reply(reply, sessionMode: mode, granted: true) == .unlock else { return false }
        return true
    }

    /// A proposal went on the caller's last turn: the next needs another.
    public mutating func spend() { turn?.spent = true }

    /// The caller's own, for a turn that ended at `limit`: not answered by the voice before then, and not its echo.
    private func counts(_ piece: Piece, before limit: Int) -> Bool {
        let spoken = voice.filter { $0.start < limit }
        // The voice spoke after these words, before the turn ended: it answered them, and the hand-over isn't about them.
        guard !spoken.contains(where: { $0.start >= piece.end }) else { return false }
        // Heard while the voice spoke, and it went on more than `cutIn` past them: its own words coming back.
        guard spoken.contains(where: { $0.start < max(piece.end, piece.start + 1) && piece.start < $0.end }) else { return true }
        return (spoken.map(\.end).max() ?? .min) <= piece.start + Self.cutIn
    }
}
