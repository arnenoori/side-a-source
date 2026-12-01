import SideAProtocol
import SideARemoteShared
import SwiftUI

/// A call's hands-free grant (docs/remote/call.md): in a session that runs without asking, one Face ID at the start lets
/// this call's instructions go without Face ID each. The host decides what it covers; the phone asks for it, says plainly
/// while it holds, and ends it with a tap.
extension CallModel {
    /// What the call screen says, under the status line, about how instructions go.
    enum Notice: Hashable { case none, confirmEach, sendsFree }

    var notice: Notice {
        if sendsFree { return .sendsFree }
        return confirmsEach ? .confirmEach : .none
    }

    /// Instructions go without Face ID each: the grant holds, and the session still runs without asking as this phone
    /// reads it. One whose mode it can't read waits for Face ID again, and the host ends the grant.
    var sendsFree: Bool { handsFree && ConfirmPolicy.handsFreeHelps(sessionMode: session?.settings?.mode) }

    /// The Face ID reason the grant is asked with at the start, or nil where it would change nothing: only a session whose
    /// replies take Face ID because it runs without asking. A host that takes no grant starts the call without asking.
    var handsFreeReason: String? {
        guard let model, let session, ConfirmPolicy.handsFreeHelps(sessionMode: session.settings?.mode), confirmsEach else { return nil }
        return Self.handsFreeReason(model.tools.title(for: session))
    }

    /// The session's title is the agent's to set, so in the prompt it is one plain line of at most `titleShown`
    /// characters: no double quote to close the prompt's own, no line break, no control or format character to hide or
    /// reorder text. An apostrophe stays.
    static func handsFreeReason(_ title: String) -> String {
        let plain = title.unicodeScalars.map { scalar -> String in
            let category = scalar.properties.generalCategory
            let hidden = [.control, .format, .lineSeparator, .paragraphSeparator].contains(category) || scalar.properties.isWhitespace
            return hidden || Self.quotes.contains(scalar) ? " " : String(scalar)
        }.joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !plain.isEmpty else { return "Send spoken instructions to this session without confirming each one" }
        let shown = plain.count > titleShown ? plain.prefix(titleShown - 1).trimmingCharacters(in: .whitespaces) + "\u{2026}" : plain
        return "Send spoken instructions to \u{201C}\(shown)\u{201D} without confirming each one"
    }

    static let titleShown = 60
    private static let quotes: Set<Unicode.Scalar> = ["\"", "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{2018}", "\u{201A}", "\u{201B}",
                                                      "\u{00AB}", "\u{00BB}", "\u{2039}", "\u{203A}", "\u{2033}", "\u{FF02}", "\u{300C}", "\u{300D}"]

    /// Sent no sooner than it was proposed, as the host checks (`CallDelivery.admits`): one for after the turn waits for
    /// it, or is the next prompt of a session between turns; one for now goes any way; a stop never goes hands-free.
    static func sendsAsProposed(_ delivery: CallDelivery, sends: Delivery?) -> Bool {
        switch delivery {
        case .now: true
        case .afterTurn: sends == nil || sends == .afterTurn
        default: false
        }
    }
}

/// Under the call's status line, in a session whose replies take Face ID. Hands-free, it says so for as long as the grant
/// holds, cards or not, and a tap ends it; otherwise each instruction waits on its card, so it steps aside for one.
struct CallSendsNotice: View {
    let call: CallModel
    /// A card is up, which says the same as "Confirm each instruction".
    let carded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if call.notice == .sendsFree {
                Button { call.confirmEachFromNow() } label: {
                    Label("Sends without confirming", systemImage: "lock.open.fill")
                        .padding(.horizontal, Space.s)
                        .frame(minHeight: Self.height)
                        .background(.white.opacity(0.14), in: .capsule)
                        .contentShape(.capsule)
                        .hitArea(vertical: 8)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityHint("Confirm each instruction with \(Biometry.current.name) from now on")
                .transition(.opacity)
            } else {
                Label("Confirm each instruction", systemImage: Biometry.current.symbol)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: Self.height)
                    .opacity(carded ? 0 : 1)
                    .accessibilityHidden(carded)
                    .accessibilityLabel("Confirm each instruction with \(Biometry.current.name)")
                    .transition(.opacity)
            }
        }
        .font(.footnote.weight(.medium))
        // Kept in place while Face ID asks and once the call is over, so the orb under it never moves.
        .opacity(call.state.isOver || call.askingHandsFree ? 0 : 1)
        .accessibilityHidden(call.state.isOver || call.askingHandsFree)
        .sensoryFeedback(.selection, trigger: call.handsFree) { was, now in was && !now }
        .animation(Motion.smooth(reduceMotion), value: call.notice)
    }

    /// The same for both, so ending the grant doesn't move what's under it.
    private static let height: CGFloat = 28
}
