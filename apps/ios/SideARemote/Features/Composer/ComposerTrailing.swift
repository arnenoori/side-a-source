/// What a session composer's trailing edge holds, for what is in the field and what the session is doing: the mic,
/// wherever a dictation can start, beside the round button's place. With nothing to send and no turn to stop, that place
/// is kept, empty, so a second dictation is a tap away and Send arriving with the first letter moves nothing.
struct ComposerTrailing: Equatable {
    enum Round: Equatable {
        case send
        case stop
        case save

        var symbol: String {
            switch self {
            case .send: "arrow.up"
            case .stop: "stop.fill"
            case .save: "checkmark"
            }
        }

        var accessibilityLabel: String {
            switch self {
            case .send: "Send"
            case .stop: "Stop"
            case .save: "Save queued message"
            }
        }
    }

    /// The round button at the edge; nil, its place kept empty.
    let round: Round?
    /// The mic beside it.
    let micBeside: Bool
    /// The composer is off: nothing at its edge shows.
    let disabled: Bool

    static func of(hasText: Bool, editing: Bool, canInterrupt: Bool, disabled: Bool) -> Self {
        let round: Round? = editing ? .save : hasText ? .send : canInterrupt ? .stop : nil
        return Self(round: round, micBeside: !disabled, disabled: disabled)
    }

    /// Whether the mic is there to tap.
    var offersMic: Bool { !disabled && micBeside }

    /// Send waits while a photo uploads, and while one that didn't upload is in the tray: its tile's Retry or Remove
    /// decides, as for a handoff or a new session, so Send never leaves it out.
    static func holds(_ photos: ComposerAttachments.Gate) -> Bool {
        if case .ready = photos { false } else { true }
    }
}
