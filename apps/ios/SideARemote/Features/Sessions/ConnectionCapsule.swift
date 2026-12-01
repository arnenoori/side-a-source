import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// One glass capsule for a Mac that isn't live, over Sessions and Accounts alike: the state, when the Mac was last seen
/// or what helps, and the action that fits. While it's on its way back the arrows turn and there's nothing to press.
/// The rest (Test Connection, Pair Again, the full reason) is on a long press and in VoiceOver's actions.
struct ConnectionCapsule: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pairingAgain = false
    @State private var testing = false
    @State private var now = Date.now

    @Environment(\.rowsFaded) private var faded

    private var tried: Date? { ConnectionTries.shared.at[model.macID] }
    private var notice: ConnectionNotice? { ConnectionNotice.shown(for: model, faded: faded, now: now, tried: tried) }

    var body: some View {
        if let notice {
            GlassEffectContainer {
                HStack(spacing: Space.s) {
                    Label {
                        label(notice)
                    } icon: {
                        ConnectionGlyph(symbol: notice.symbol, trying: notice.trying, tint: notice.tint)
                    }
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    if let action = notice.action { button(action) }
                }
                // The button sits just inside the capsule's end, one rounded shape inside another.
                .padding(.leading, Space.m)
                .padding(.trailing, notice.action == nil ? Space.m : Self.inset)
                .padding(.vertical, Self.inset)
                .frame(minHeight: 48)
                .glassEffect(.regular, in: .capsule)
                .contentShape(.capsule)
                .contextMenu {
                    if case .offline(let reason) = model.mac.shown {
                        Section(reason.message(mac: model.mac.name)) { more }
                    }
                }
                .accessibilityActions { more }
                .animation(Motion.smooth(reduceMotion), value: notice)
            }
            .modifier(ConnectionClock(state: model.mac.shown, tried: tried, now: $now))
            .pairAgain($pairingAgain, mac: model.mac.name)
            .sheet(isPresented: $testing) {
                if let link = model.link { NavigationStack { TestConnectionView(link: link) } }
            }
        }
    }

    private static let inset: CGFloat = 6

    private func label(_ notice: ConnectionNotice) -> some View {
        // A change of state swaps the words, rather than fading the old ones over the new.
        VStack(alignment: .leading, spacing: 1) {
            // A name too long for the room gives way whole ("Removed from this Mac"), rather than being cut mid-word
            // against the button.
            ViewThatFits(in: .horizontal) {
                title(notice.title)
                if let short = notice.short { title(short) }
                if let brief = notice.brief { title(brief) }
            }
            if let detail = detailText(notice.detail) {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.identity)
            }
        }
        .minimumScaleFactor(0.85)
        .transaction { $0.animation = nil }
    }

    private func title(_ words: String) -> some View {
        Text(words)
            .fontWeight(.semibold)
            .lineLimit(1)
            .contentTransition(.identity)
    }

    private func detailText(_ detail: ConnectionNotice.Detail) -> String? {
        switch detail {
        case .none: nil
        case .age: ConnectionNotice.lastSeen(model.mac.lastSeen, now: now)
        case .hint(let hint): hint
        }
    }

    private func button(_ action: ConnectionNotice.Action) -> some View {
        Button(action.title) { perform(action) }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .fixedSize()
            // Drawn at the regular size; it answers a touch over the capsule's full height.
            .hitArea(vertical: Self.inset)
            .disabled(action == .tryAgain && model.link == nil && !model.isDemo)
    }

    @ViewBuilder private var more: some View {
        if model.link != nil, case .offline(let reason) = model.mac.shown, reason.comesBack {
            Button("Test Connection", systemImage: "stethoscope") { testing = true }
        }
        if notice?.action != .pairAgain, case .offline(let reason) = model.mac.shown, reason.offersPairAgain {
            Button("Pair Again", systemImage: "qrcode.viewfinder") { pairingAgain = true }
        }
    }

    private func perform(_ action: ConnectionNotice.Action) {
        MacFixEffect(action).run(on: model, open: { openURL($0) }) { pairingAgain = true }
    }

}

extension View {
    /// The capsule as a list row: no ground or separator of its own, as wide as the rows' content.
    /// `grouped`: in an inset grouped list, whose sections bring their own margins.
    func capsuleRow(grouped: Bool = false) -> some View { modifier(CapsuleRow(grouped: grouped)) }
}

private struct CapsuleRow: ViewModifier {
    let grouped: Bool
    /// Set only in the iPad sidebar, whose inset grouped sections bring their own margins.
    @Environment(\.sidebarSelection) private var sidebar

    func body(content: Content) -> some View {
        let side = sidebar == nil && !grouped ? Space.m : 0
        return content
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: Space.xxs, leading: side, bottom: Space.xs, trailing: side))
    }
}
