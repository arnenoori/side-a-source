import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI
import UIKit

/// The computer chip at the top of Sessions, Accounts and Search: which computer the list shows and how it's connected.
/// A tap opens the panel out of it, for one computer or several.
struct MacsMenu: View {
    /// False where a capsule under the chip already says the connection's state.
    var namesState = true
    @Environment(AppRoot.self) private var root
    @Environment(\.sidebarSelection) private var sidebarSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var zoom
    @State private var open = false
    @State private var slow = false

    /// The one computer the chip names: the only one, or the one chosen; nil while every one is shown.
    private var chosen: AppModel? { root.macs.count == 1 ? root.macs.first : root.shown.flatMap(root.model(for:)) }
    private var kinds: HostOS { root.macs.map(\.mac.kind).shared }

    var body: some View {
        Button { open = true } label: {
            MacChipLabel(state: state, symbol: chosen?.mac.symbol ?? "display.2", namesState: namesState, tried: tried, tint: chosen?.mac.tagColor?.color) {
                MacChipName(name: chosen?.mac.name ?? "All \(kinds.titlePlural)", inSidebar: sidebarSelection != nil)
                    .contentTransition(.opacity)
                if state == .connecting, slow {
                    Image(systemName: "ellipsis").font(.caption).symbolEffect(.variableColor.iterative, options: .repeat(.continuous))
                }
            }
            .padding(.horizontal, 6)
            .fixedSize(horizontal: sidebarSelection == nil, vertical: false)
            // The iPad sidebar's toolbar shares its column with New Session, which the bar would otherwise fold into
            // an overflow menu; the name gives way instead.
            .frame(maxWidth: sidebarSelection == nil ? nil : 150, alignment: .leading)
            .animation(Motion.smooth(reduceMotion), value: state)
        }
        .chipTypeSize()
        .matchedTransitionSource(id: MacPanel.zoomID, in: zoom)
        .task(id: state == .connecting) {
            slow = false
            guard state == .connecting else { return }
            try? await Task.sleep(for: .milliseconds(600))
            slow = true
        }
        .macPanel(isPresented: $open, zoom: zoom)
        .accessibilityLabel(chosen.map { [ $0.mac.name, $0.mac.tagLabel ?? "", MacCardStatus($0).title ].filter { !$0.isEmpty }.joined(separator: ", ") } ?? "All \(kinds.titlePlural)")
        .accessibilityHint(root.macs.count > 1 ? "Chooses which \(kinds.plural) to show" : "Shows \(kinds.the(chosen?.mac.name))'s status")
        #if DEBUG
        .task { if DemoMacPanel.takeOpen() { open = true } }
        #endif
    }

    private var summary: (state: MacConnection.State, tried: Date?) { Self.summary(of: root.visible) }
    private var tried: Date? { summary.tried }
    private var state: MacConnection.State { summary.state }

    /// Unseen this long, a computer is switched off or left somewhere, which is no news to whoever switched it off.
    static let offAfter: TimeInterval = 86_400

    /// Picks one representative computer so both chip state and `lastTriedAt` come from the same machine. One that's off
    /// doesn't count beside one that's live, or the chip would warn for as long as it stays off; its own card still says so.
    static func summary(of visible: [AppModel], now: Date = .now) -> (state: MacConnection.State, tried: Date?) {
        guard !visible.isEmpty else { return (.connecting, nil) }
        let visible = visible.contains { $0.mac.said == .live } ? visible.filter { !isOff($0.mac, now: now) } : visible
        if let offline = visible.first(where: { $0.mac.said.isOffline }) {
            return (offline.mac.said, offline.mac.lastTriedAt)
        }
        if let reconnecting = visible.first(where: { if case .reconnecting = $0.mac.said { true } else { false } }) {
            return (reconnecting.mac.said, reconnecting.mac.lastTriedAt)
        }
        if let connecting = visible.first(where: { $0.mac.said == .connecting }) {
            return (connecting.mac.said, connecting.mac.lastTriedAt)
        }
        return (.live, visible.first?.mac.lastTriedAt)
    }

    /// Trying again counts as off too: every return to the app tries it. A pairing or an update only a person can mend
    /// doesn't, however old.
    private static func isOff(_ mac: MacConnection, now: Date) -> Bool {
        guard mac.said != .live, now.timeIntervalSince(mac.lastSeen) > offAfter else { return false }
        if case .offline(let reason) = mac.said { return reason.passes }
        return true
    }
}

/// A dropped connection reads in the chip itself; a banner for a blip of a second made the list jump.
struct MacChipLabel<Name: View>: View {
    let state: MacConnection.State
    let symbol: String
    var namesState = true
    var tried: Date?
    var tint: Color?
    @ViewBuilder var name: Name
    @State private var now = Date.now

    var body: some View {
        HStack(spacing: 6) {
            // Past its first seconds a reconnect reads as out of reach, as the capsule says: the name and its mark.
            if case .reconnecting = state, namesState, ConnectionNotice.isTrying(state, now: now, tried: tried) {
                ConnectionGlyph(symbol: ConnectionNotice.tryingSymbol, trying: true).font(.footnote.weight(.medium))
                Text(ConnectionNotice.reconnecting).font(.subheadline.weight(.medium)).lineLimit(1)
            } else {
                Image(systemName: symbol)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
                name
                ConnectionDot(state: state, tried: tried)
            }
        }
        .modifier(ConnectionClock(state: state, tried: tried, now: $now))
    }
}

/// Every computer this phone pairs with, one card each, and "All Macs" over them when there are several. Picking another
/// shows its sessions alone and closes the panel; each card's ⓘ opens the rest of what can be done with it.
struct MacPanel: View {
    static let zoomID = "mac-panel"
    /// The panel's width where it's a popover off the chip, on an iPad.
    static let popoverWidth: CGFloat = 400

    /// The computer whose card to scroll to, for a section header that opened the panel.
    var focus: String?
    /// The cards' height, measured before the sheet opened so it opens at its size rather than settling into it.
    var fitted: CGFloat?
    var popover = false
    var onPairAnother: () -> Void = {}
    @Environment(AppRoot.self) private var root
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var path: [SettingsPage] = []
    @State private var renaming: Renaming?
    @State private var height: CGFloat?
    /// The sheet's bar over the cards, once it's open: taller on an iPad than on a phone. Read from the scroll view's
    /// insets rather than from the sheet's height, which changes with it. A phone's sheet adds the home indicator's
    /// strip under a height detent by itself, so that comes off; the cards' own margin is enough there.
    @State private var bar: CGFloat?
    @State private var picks = 0
    /// Under Reduce Motion the panel fades in on a sheet put up without moving.
    @State private var faded = false

    private var kinds: HostOS { root.macs.map(\.mac.kind).shared }
    /// The one computer's name, or what they are together.
    private var title: String { root.macs.count == 1 ? root.macs[0].mac.name : kinds.titlePlural }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
                ScrollView {
                    MacPanelCards(pick: pick, details: { path.append(.mac($0)) }, rename: { renaming = Renaming(id: $0) },
                                  testConnection: { path.append(.test($0)) }, pairAnother: { onPairAnother() })
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                        .animation(Motion.smooth(reduceMotion), value: root.macs.map(\.mac.said))
                        .animation(Motion.smooth(reduceMotion), value: root.shown)
                }
                .onAppear { if let focus { proxy.scrollTo(focus, anchor: .top) } }
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentInsets.top - $0.contentInsets.bottom } action: { bar = $1 }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { close() }.keyboardShortcut(.cancelAction)
                }
            }
            .navigationDestination(for: SettingsPage.self) { MacPage(page: $0) }
        }
        .frame(width: popover ? Self.popoverWidth : nil, height: popover ? popoverHeight : nil)
        .opacity(fading && !faded ? 0 : 1)
        .onAppear { if fading { withAnimation(.easeOut(duration: 0.25)) { faded = true } } }
        .presentationDetents(detents)
        .presentationBackground { Color(.systemGroupedBackground).opacity(fading && !faded ? 0 : 1) }
        .sensoryFeedback(.selection, trigger: picks)
        .sheet(item: $renaming) { target in
            if let mac = root.model(for: target.id) { MacNameSheet(mac: mac.mac, macID: mac.macID, persist: !mac.isDemo) }
        }
        #if DEBUG
        .task {
            if let id = DemoMacPanel.detail(in: root) {
                path = [.mac(id)]
            } else if let id = DemoMacPanel.nameEditor(in: root) {
                path = [.mac(id), .name(id)]
            } else if let id = DemoMacPanel.renaming(in: root) {
                renaming = Renaming(id: id)
            }
        }
        #endif
    }

    /// The computer whose name is being edited, by its id.
    private struct Renaming: Identifiable { let id: String }

    private var cards: CGFloat? { (height ?? fitted).flatMap { $0 > 0 ? $0 : nil } }
    private var barHeight: CGFloat { bar.flatMap { $0 > 0 ? $0 : nil } ?? Self.phoneBar }

    /// Just tall enough for the cards, and full height for a computer's page or more cards than fit.
    private var detents: Set<PresentationDetent> {
        guard path.isEmpty, let cards else { return [.large] }
        return [.height(cards + barHeight), .large]
    }

    /// A popover can't grow by dragging, so a computer's page gets a page's height.
    private var popoverHeight: CGFloat {
        guard path.isEmpty, let cards else { return Self.popoverPage }
        return min(cards + barHeight, Self.popoverPage)
    }

    private static let popoverPage: CGFloat = 680

    /// The bar and grabber over the cards on a phone, until the sheet is open to measure them.
    private static let phoneBar: CGFloat = 48

    private var fading: Bool { reduceMotion && !popover }

    private func pick(_ id: String?) {
        var changed = false
        withAnimation(Motion.smooth(reduceMotion)) { changed = Self.choose(id, in: root) }
        guard changed else { return }
        picks += 1
        close()
    }

    private func close() { dismiss() }

    /// Lists, Accounts and Search show this computer alone, or every one for nil. True when that's a change, which closes
    /// the panel: a switch is the chip and a card. Picking the one already shown leaves the panel open.
    static func choose(_ id: String?, in root: AppRoot) -> Bool {
        guard root.shown != id else { return false }
        root.shown = id
        return true
    }

    /// A card shows its memory, battery and Keep Awake while it's the one shown or the only one; the rest keep to a
    /// line or two, so a switcher of several fits without scrolling.
    static func expands(_ id: String, among count: Int, shown: String?) -> Bool { count == 1 || shown == id }

    /// Reachable computers appear before offline ones, keeping pairing order within each group.
    static func ordered(_ macs: [AppModel]) -> [AppModel] {
        guard macs.count > 1 else { return macs }
        let online = macs.filter { !$0.mac.said.isOffline }
        let offline = macs.filter { $0.mac.said.isOffline }
        return online + offline
    }
}

/// The panel's cards: "All Macs" when there are several, then each computer (online first), and a Pair Another action.
struct MacPanelCards: View {
    let pick: (String?) -> Void
    let details: (String) -> Void
    var rename: (String) -> Void = { _ in }
    var testConnection: (String) -> Void = { _ in }
    var pairAnother: () -> Void = {}
    @Environment(AppRoot.self) private var root
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsNameTip: Bool {
        root.macs.count > 1
            && !root.macs.contains { $0.mac.isNicknamed || $0.mac.tagLabel != nil || $0.mac.tagColor != nil }
            && !root.tips.isDismissed(.labelComputers)
    }

    var body: some View {
        let many = root.macs.count > 1
        let ordered = MacPanel.ordered(root.macs)
        let mixedOS = Set(root.macs.map(\.mac.kind)).count > 1
        let kinds = root.macs.map(\.mac.kind).shared
        VStack(spacing: Space.s) {
            // This phone's own trouble, said once rather than on every card.
            if root.macs.contains(where: { $0.mac.said == .offline(.noNetwork) }) {
                Label(ConnectionNotice.phoneOffline, systemImage: MacConnection.Offline.noNetwork.symbol)
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.xs)
                    .padding(.bottom, Space.xxs)
            }
            if showsNameTip, let first = ordered.first {
                InlineTipBanner(symbol: "pencil", title: "Name your \(kinds.plural) to tell them apart", actionTitle: "Rename") {
                    rename(first.macID)
                } onDismiss: {
                    withAnimation(Motion.snappy(reduceMotion)) { root.tips.dismiss(.labelComputers) }
                }
                .transition(.opacity)
            }
            if many { AllMacsChoice(selected: root.shown == nil) { pick(nil) } }
            ForEach(ordered, id: \.macID) { mac in
                MacCard(selectable: many, selected: many && root.shown == mac.macID,
                        expanded: MacPanel.expands(mac.macID, among: root.macs.count, shown: root.shown),
                        mixedOS: mixedOS,
                        select: { pick(mac.macID) }, details: { details(mac.macID) },
                        rename: { rename(mac.macID) }, testConnection: { testConnection(mac.macID) })
                    .environment(mac)
                    .id(mac.macID)
            }
            if !root.reviewing {
                Button(action: pairAnother) {
                    Label("Pair Another \(kinds.titleNoun)", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.tint)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .macCard(selected: false)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.xxs)
        // A little more than the sides: the sheet's bottom corners are rounder than the cards'.
        .padding(.bottom, Space.xl)
    }
}

extension View {
    /// Opens the panel, growing it out of `zoom`'s source where there is one, or as a popover off it in an iPad's
    /// sidebar. The cards are laid out once, unseen, at the panel's width first, so it opens at the height they need.
    func macPanel(isPresented: Binding<Bool>, focus: String? = nil, zoom: Namespace.ID? = nil) -> some View {
        modifier(MacPanelPresenter(isPresented: isPresented, focus: focus, zoom: zoom))
    }
}

private struct MacPanelPresenter: ViewModifier {
    @Binding var isPresented: Bool
    let focus: String?
    let zoom: Namespace.ID?
    @Environment(AppRoot.self) private var root
    @Environment(\.windowSize) private var window
    @Environment(\.sidebarSelection) private var sidebarSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fitted: CGFloat?
    @State private var shown = false
    @State private var pairing = false
    @State private var wantsPair = false

    /// A sheet short of full height floats in from the screen's edges by this much.
    private static let inset: CGFloat = 9

    private var measures: Bool { isPresented && !shown && window.width > 200 }
    /// Off the chip in an iPad's sidebar, the panel points at it, as a popover; a sheet would rise far from it.
    private var popover: Bool { zoom != nil && sidebarSelection != nil }
    private var width: CGFloat { popover ? MacPanel.popoverWidth : window.width - 2 * Self.inset }

    func body(content: Content) -> some View {
        content
            .background(alignment: .topLeading) {
                if measures {
                    MacPanelCards(pick: { _ in }, details: { _ in })
                        // The app holds its own text at xxLarge; a sheet takes the person's size, so the copy does too.
                        .dynamicTypeSize(DynamicTypeSize(UIApplication.shared.preferredContentSizeCategory) ?? .large)
                        .frame(width: width)
                        .fixedSize(horizontal: true, vertical: true)
                        .hidden()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            fitted = height
                            // Under Reduce Motion the sheet goes up still and the panel fades in on it.
                            shown = true
                        }
                }
            }
            .onChange(of: isPresented) { _, open in
                if open, window.width <= 200 { shown = true }
                if !open { shown = false }
            }
            .sheet(isPresented: Binding { shown && !popover } set: { if !$0 { shown = false; isPresented = false } },
                   onDismiss: presentPendingPairing) {
                // Under Reduce Motion the system's own sheet, which fades in, rather than a zoom it would drop to a cut.
                if let zoom, !reduceMotion {
                    MacPanel(focus: focus, fitted: fitted, onPairAnother: requestPairAnother)
                        .navigationTransition(.zoom(sourceID: MacPanel.zoomID, in: zoom))
                } else {
                    MacPanel(focus: focus, fitted: fitted, onPairAnother: requestPairAnother)
                }
            }
            // Under Reduce Motion the sheet goes up still and the panel fades in on it. It goes down the system's way: a
            // sheet taken down without its animation stays on screen.
            .transaction(value: shown) { [shown] in if reduceMotion && !popover && shown { $0.disablesAnimations = true } }
            .popover(isPresented: Binding { shown && popover } set: { if !$0 { shown = false; isPresented = false; presentPendingPairing() } },
                     arrowEdge: .top) {
                MacPanel(focus: focus, fitted: fitted, popover: true, onPairAnother: requestPairAnother)
            }
            .fullScreenCover(isPresented: $pairing) {
                ScannerScreen(title: "Pair Another \(root.macs.map(\.mac.kind).shared.titleNoun)")
            }
    }

    private func requestPairAnother() {
        wantsPair = true
        shown = false
        isPresented = false
        if popover { presentPendingPairing() }
    }

    private func presentPendingPairing() {
        guard wantsPair else { return }
        wantsPair = false
        pairing = true
    }
}

/// "All Macs": every computer's sessions together, and what they're busy with. How many are connected is the cards'
/// to say.
private struct AllMacsChoice: View {
    let selected: Bool
    let pick: () -> Void
    @Environment(AppRoot.self) private var root
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let kinds = root.macs.map(\.mac.kind).shared
        let live = root.macs.filter { $0.mac.said == .live }
        let activity = MacActivity.all(live)
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.s))
            : AnyLayout(HStackLayout(spacing: Space.s))
        Button(action: pick) {
            layout {
                MacTile(symbol: "display.2", tone: live.isEmpty ? .away : .live, selected: selected)
                VStack(alignment: .leading, spacing: 3) {
                    Text("All \(kinds.titlePlural)").font(.headline)
                    MacActivityLine(activity: activity)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(Space.m)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .macCard(selected: selected)
        .accessibilityLabel(["All \(kinds.titlePlural)", activity.spoken].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? "" : "Shows every \(kinds.noun)'s sessions together")
    }
}
