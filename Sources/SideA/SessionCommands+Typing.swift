import Foundation
import SideACore
import SideAProtocol

extension SessionCommands.Failure {
    static let continueHere = "Continue this session here to reply."
    static let needsTmux = "Install tmux 3.4 or later on the Mac to reply."

    /// A refusal from the delivery table. One that points the phone at Continue does so only when Continue can take the
    /// session: without tmux the words say what to install, and a session Continue refuses says why.
    static func refused(_ refusal: RemoteDelivery.Refusal, hosting: Bool, continueRefusal: String?) -> Self {
        guard refusal == .continueOnPhone else { return .cannotDeliver(refusal) }
        guard hosting else { return Self(status: 409, code: .cannotDeliver, message: needsTmux) }
        if let continueRefusal { return Self(status: 409, code: .cannotDeliver, message: continueRefusal) }
        return .cannotDeliver(refusal)
    }

    /// A reply that couldn't be typed into the session's own terminal. Where a retry would meet the same thing or type it
    /// twice, and Continue can take the session, the phone is pointed at Continue; its words stay what went wrong.
    static func typing(_ error: TerminalTyping.Failure, continues: Bool) -> Self {
        Self(status: 409, code: .cannotDeliver, message: error.message, details: !error.retries && continues ? ["hint": "continueOnPhone"] : nil)
    }
}

extension SessionCommands {
    func refused(_ refusal: RemoteDelivery.Refusal, target: Target) -> Failure {
        let why = target.live.map(HostedSessions.continueRefusal) ?? "That session isn't running on the Mac any more."
        return .refused(refusal, hosting: store.hosted.available, continueRefusal: why)
    }

    /// Judged on the session as it is now: one the message did reach is working, and Continue leaves it running.
    func typing(_ error: TerminalTyping.Failure, live: LiveSession) -> Failure {
        let now = store.sessions.live.first { $0.pid == live.pid && $0.started == live.started } ?? live
        return .typing(error, continues: store.hosted.available && HostedSessions.continueRefusal(now) == nil)
    }
}
