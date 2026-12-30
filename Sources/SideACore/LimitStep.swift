/// What to do with a session's own limit error, which the account's last reading may not show yet.
public enum LimitStep: Equatable, Sendable {
    /// The account's own reading is newer, so it already says.
    case ignore
    /// It may be about the login the session held before, so the account is read before anyone is told or moved.
    case ask
    /// The limit counts as full.
    case take

    /// `at`: when the error came. `readAt`, `askedAt`: when the account's last reading is from, and when one was last asked for.
    /// An unsure error is taken only when asking gave no answer: a full account mustn't look free because its usage can't be read.
    public static func next(at: Double, unsure: Bool, readAt: Double?, askedAt: Double?, reading: Bool, canAsk: Bool) -> LimitStep {
        guard at > readAt ?? 0 else { return .ignore }
        guard unsure else { return .take }
        if reading { return .ask }
        return canAsk && (askedAt ?? 0) < at ? .ask : .take
    }
}
