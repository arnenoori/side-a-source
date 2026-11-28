import SideAProtocol
import SideARemoteShared

/// The Not-sent line under the field: what follows "Not sent", and the one thing it offers, from the Mac's refusal and
/// where the session stands now. Retry only where sending the same words the same way again can work.
struct UnsentLine: Equatable {
    enum Action: Equatable {
        case retry
        /// Continue on iPhone, then send: in Side A's terminal a reply can be typed.
        case continueOnPhone
        /// Its conversation starts again in Side A with the message.
        case resume
        /// The hosted pane, to clear what is already typed in its prompt.
        case openTerminal(String)

        var title: String {
            switch self {
            case .retry: "Retry"
            case .continueOnPhone: "Continue on \(ThisDevice.kind)"
            case .resume: "Resume"
            case .openTerminal: "Open Terminal"
            }
        }
    }

    /// Nil shows "Not sent" alone.
    var detail: String?
    var action: Action?

    struct Context: Equatable {
        var listed = true
        /// Side A hosts it, so a reply is typed into its pane.
        var hosted = false
        /// Idle or finished: not working, nothing asked.
        var idle = true
        /// Continue on iPhone can move it into Side A.
        var continues = false
        /// Send would move it into Side A first (`needsContinue`).
        var sendContinues = false
        /// Its conversation and folder are known and the Mac can host.
        var resumes = false
        /// The hosted pane this phone can open.
        var terminal: String?
        var mac = "the Mac"
    }

    static func decide(reason: String, refusal: ReplyRefusal?, _ now: Context) -> UnsentLine {
        let refusal = refusal ?? ReplyRefusal.restored(reason)
        if refusal?.hint == .setup || refusal?.code == .tmuxMissing { return UnsentLine(detail: reason) }
        if !now.listed { return UnsentLine(detail: refusal?.said(reason) ?? reason, action: now.resumes ? .resume : nil) }
        switch refusal?.hint {
        case .continueOnPhone?:
            if now.continues { return UnsentLine(action: .continueOnPhone) }
            // Hosted since, or working again: a reply no longer goes to the terminal that couldn't take it.
            if now.hosted || !now.idle { return UnsentLine(action: .retry) }
            return UnsentLine(detail: "Reply from its terminal on \(now.mac).")
        case .composerBusy?:
            return UnsentLine(detail: reason, action: now.terminal.map(Action.openTerminal))
        default:
            break
        }
        if refusal?.code == .sessionNotFound { return UnsentLine(detail: reason, action: now.resumes ? .resume : nil) }
        return UnsentLine(detail: reason, action: now.sendContinues ? .continueOnPhone : .retry)
    }
}
