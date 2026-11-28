import SideAProtocol
import SideARemoteKit

/// What the Mac said when it refused a reply besides its words, so the unsent line offers only what can still work.
struct ReplyRefusal: Hashable, Sendable {
    /// A refusal's `details.hint` (protocol, Errors). Open: a newer Mac may send one this phone doesn't know.
    struct Hint: OpenEnum {
        let rawValue: String
        /// Moving the session into Side A gets the message through: the terminal it is in can't take it.
        static let continueOnPhone = Self(rawValue: "continueOnPhone")
        /// Something is already typed in a hosted session's prompt.
        static let composerBusy = Self(rawValue: "composerBusy")
        /// The conversation already runs: starting it again is refused.
        static let alreadyLive = Self(rawValue: "alreadyLive")
        static let tryAgain = Self(rawValue: "tryAgain")
        /// Nothing reaches this session until something is set up on the Mac, which its message names.
        static let setup = Self(rawValue: "setup")
    }

    let code: ErrorCode
    let hint: Hint?

    init(code: ErrorCode, hint: Hint? = nil) { self.code = code; self.hint = hint }

    init(_ error: APIError) { self.init(code: error.code, hint: error.details?["hint"].map(Hint.init(rawValue:))) }

    init?(_ outcome: OutboxOutcome?) {
        guard case .failed(let error)? = outcome else { return nil }
        self.init(error)
    }

    /// What a call threw: only the Mac's answer refuses; a timeout or a lost connection says nothing about the session.
    init?(thrown error: any Error) {
        guard let failure = error as? RemoteFailure else { return nil }
        self.init(failure.error)
    }

    /// What this phone says for it. A Mac's continue refusal tells the reader to "Continue it in Side A Remote", which is
    /// the app they are reading it in.
    func said(_ message: String) -> String { hint == .continueOnPhone ? Self.continueReason : message }

    static let continueReason = "Side A couldn't get it into its terminal."

    /// One read back with its words alone (after a relaunch, or from another process), whose words still say what it was.
    static func restored(_ reason: String) -> ReplyRefusal? {
        guard reason.hasPrefix(continueReason) || reason.hasPrefix(olderContinue) else { return nil }
        return ReplyRefusal(code: .cannotDeliver, hint: .continueOnPhone)
    }

    /// An older Mac's words for `continueOnPhone`, the only ones it sends with that hint.
    private static let olderContinue = "This session isn't running. Continue it in Side A Remote"
}
