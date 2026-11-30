import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// What the list says about a Mac that isn't live, in a few words, and the one thing worth doing about it.
struct ConnectionNotice: Equatable {
    enum Action: Equatable {
        case tryAgain, pairAgain, openTailscale, updateApp, checkAgain

        var title: String {
            switch self {
            case .tryAgain: "Try Again"
            case .pairAgain: "Pair Again"
            case .openTailscale: "Open Tailscale"
            case .updateApp: "Update"
            case .checkAgain: "Check Again"
            }
        }
    }

    /// The second line: what the person can do about it when only they can, else how old the list under it is.
    enum Detail: Equatable {
        case none, age
        case hint(String)
    }

    let symbol: String
    let title: String
    let action: Action?
    var detail = Detail.age

    private init(_ symbol: String, _ title: String, _ action: Action?, detail: Detail = .age) {
        self.symbol = symbol; self.title = title; self.action = action; self.detail = detail
    }

    /// Nil when there is nothing to say: the Mac is live (and paired fully), or this phone is still making its first try.
    init?(_ state: MacConnection.State, mac: String, needsKeys: Bool = false) {
        switch state {
        case .live where needsKeys:
            self.init(Biometry.current.symbol, "Pair again to approve from this \(ThisDevice.kind)", .pairAgain, detail: .none)
        case .live, .connecting:
            return nil
        case .reconnecting:
            self.init("arrow.trianglehead.2.clockwise", "Reconnecting…", .tryAgain)
        case .offline(let reason):
            switch reason {
            case .macAsleep: self.init("moon.zzz", "\(mac) is asleep", .tryAgain)
            case .macUnreachable: self.init("wifi.exclamationmark", "Can't reach \(mac)", .tryAgain, detail: .hint("It may be asleep or Side A is closed"))
            // The phone keeps trying by itself; what helps is on the Mac.
            case .notResponding: self.init("exclamationmark.triangle", "Side A isn't responding", nil, detail: .hint("Quit and reopen it on \(mac)"))
            case .tailscaleOff: self.init("network.slash", "Tailscale is off", .openTailscale)
            case .noNetwork: self.init("wifi.slash", "No internet connection", nil)
            // The relay only turns away a phone the Mac no longer knows: the same fix as a removed one.
            case .relayRefused: self.init("iphone.slash", "\(mac) doesn't know this \(ThisDevice.kind)", .pairAgain)
            case .revoked: self.init("iphone.slash", "Removed from \(mac)", .pairAgain)
            case .keyChanged: self.init("key.slash", "\(mac) has a new security key", .pairAgain)
            case .incompatible: self.init("arrow.down.circle", "Update Side A on \(mac)", .checkAgain)
            case .appOutdated: self.init("arrow.down.circle", "Update Side A Remote", .updateApp)
            }
        }
    }
}

/// One glass capsule for a Mac that isn't live, in place of the banner rows: the state, how old the list under it is,
/// and the action that fits. The rest (Test Connection, the full reason) is on a long press and in VoiceOver's actions.
struct ConnectionCapsule: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var pairingAgain = false
    @State private var testing = false

    @Environment(\.rowsFaded) private var faded

    /// Shown with the faded rows (`ListFade`), not before: a reconnect on every return to the app would flash it.
    private var notice: ConnectionNotice? {
        guard model.mac.shown == .live || faded else { return nil }
        return ConnectionNotice(model.mac.shown, mac: model.mac.name, needsKeys: model.tools.needsKeys)
    }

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
