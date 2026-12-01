import SideAProtocol

/// What the OpenAI key's row in Settings shows, worked out apart from drawing it.
struct KeyRowLook: Equatable {
    /// Drawn after the saved key: nothing until a test has passed, since the key shown already says it is saved.
    enum Mark: Equatable { case checking, works }

    /// What fixes the problem the status line names.
    enum Fix: Equatable {
        case replaceKey, editPermissions, addCredit, testAgain

        var title: String {
            switch self {
            case .replaceKey: "Replace Key…"
            case .editPermissions: "Edit Permissions"
            case .addCredit: "Add Credit"
            case .testAgain: "Test Again"
            }
        }
    }

    /// The field to paste a key in, rather than the saved key.
    var entry: Bool
    var mark: Mark?
    /// One line naming what is wrong: the Keychain's words, or Test's answer.
    var status: String?
    var fix: Fix?
    /// What VoiceOver says of the saved key, before its last four.
    var spoken = ""
    /// The saved key's last four, spelled out after `spoken`; nil for a key too short to show any of.
    var ending: String?
    /// The menu's test item: "Again" only once there has been a first.
    var testTitle = "Test Key"

    @MainActor init(_ transcription: RemoteTranscription, replacing: Bool) {
        entry = !transcription.hasKey || replacing
        status = transcription.error
        guard !entry else { return }
        let masked = transcription.masked ?? ""
        ending = masked.hasPrefix("•") || masked.isEmpty ? nil : String(masked.suffix(4))
        switch transcription.test {
        case .idle:
            spoken = "Key saved"
        case .running:
            mark = .checking
            spoken = "Checking the key"
        case .heard:
            mark = .works
            spoken = "The key works"
        case .failed(let problem):
            spoken = "Key saved"
            status = status ?? problem.message
            fix = Self.fix(problem)
        }
        testTitle = transcription.test == .idle ? "Test Key" : "Test Again"
    }

    static func fix(_ problem: RemoteTranscription.Problem) -> Fix {
        switch problem {
        case .key(.wrong): .replaceKey
        // A restricted key is usually fixed where it was made; Replace Key… stays in the menu.
        case .key(.permission): .editPermissions
        case .key(.credit): .addCredit
        case .unreachable, .busy, .noRecording, .other: .testAgain
        }
    }
}
