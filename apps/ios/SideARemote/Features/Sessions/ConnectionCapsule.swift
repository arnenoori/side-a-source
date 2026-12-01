import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// One glass capsule for a Mac that isn't live, in place of the banner rows: the state, how old the list under it is,
/// and the action that fits. The rest (Test Connection, the full reason) is on a long press and in VoiceOver's actions.
struct ConnectionCapsule: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var pairingAgain = false
    @State private var testing = false

    @Environment(\.rowsFaded) private var faded

    private var notice: ConnectionNotice? { ConnectionNotice.shown(for: model, faded: faded) }

    var body: some View {
        if let notice {
            GlassEffectContainer {
                HStack(spacing: Space.xs) {
                    Label {
                        label(notice)
                    } icon: {
                        Image(systemName: notice.symbol).foregroundStyle(.secondary)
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
            }
            .pairAgain($pairingAgain, mac: model.mac.name)
            .sheet(isPresented: $testing) {
                if let link = model.link { NavigationStack { TestConnectionView(link: link) } }
            }
        }
    }

    private static let inset: CGFloat = 6

    private func label(_ notice: ConnectionNotice) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(notice.title)
                .fontWeight(.semibold)
                .lineLimit(1)
            if let detail = detailText(notice.detail) {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .minimumScaleFactor(0.85)
    }

    private func detailText(_ detail: ConnectionNotice.Detail) -> String? {
        switch detail {
        case .none: nil
        case .age: Formatting.age(of: model.mac.lastSeen)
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
        switch action {
        case .tryAgain, .checkAgain:
            if let engine = model.link?.engine { Task { await engine.reconnectNow() } }
        case .pairAgain: pairingAgain = true
        case .openTailscale: openURL(Tailscale.installed ? Tailscale.app : Tailscale.appStore)
        case .updateApp: openURL(SideARemoteApp.appStore)
        }
    }

}

extension View {
    /// The capsule as a list row: no ground or separator of its own, as wide as the rows' content.
    func capsuleRow() -> some View { modifier(CapsuleRow()) }
}

private struct CapsuleRow: ViewModifier {
    /// Set only in the iPad sidebar, whose inset grouped sections bring their own margins.
    @Environment(\.sidebarSelection) private var sidebar

    func body(content: Content) -> some View {
        let side = sidebar == nil ? Space.m : 0
        return content
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: Space.xxs, leading: side, bottom: Space.xs, trailing: side))
    }
}
