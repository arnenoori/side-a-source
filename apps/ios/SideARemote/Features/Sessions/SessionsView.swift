import SideAProtocol
import SideASessionKit
import SideARemoteKit
import SideARemoteShared
import SwiftUI

struct SessionsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppRoot.self) private var root
    @AppStorage(PrefKey.notificationsCardDone) private var notificationsCardDone = false
    @State private var notificationsUndetermined = false
    @AppStorage(PrefKey.notificationsOffDone) private var notificationsOffDone = false
    @State private var notificationsDenied = false
    @Environment(\.scenePhase) private var scenePhase

    private var model: AppModel { root.current }
    private var everyMac: Bool { root.macs.count > 1 && root.shown == nil }

    private var showsNotificationsCard: Bool {
        notificationsUndetermined && !notificationsCardDone
            && (!model.isDemo || ProcessInfo.processInfo.arguments.contains("--setup-cards"))
    }
    private var showsNotificationsOff: Bool { notificationsDenied && !notificationsOffDone && !model.isDemo }
    @State private var showsMac: MacPick?
    @State private var query = ""
    @State private var searching = false
    @State private var earlier = EarlierSearch()
    @Environment(KeyRequests.self) private var keys: KeyRequests?

    private var canStart: Bool { root.canStartSession }
    @State private var clock = ListClock()

    /// The capsule over a single Mac's list; with every Mac shown, each one's sits under its own header.
    private var showsCapsule: Bool {
        guard !everyMac, !model.coversAsleep else { return false }
        if needsPairing, model.sessions.sessions.isEmpty, !nothingFound { return false }
        return ConnectionNotice(model) != nil
    }

    private var needsPairing: Bool { if case .offline(let reason) = model.mac.said { reason.needsPairing } else { false } }

    var body: some View {
        List {
            // A row, not an inset over the list: an inset that grows once the list is laid out (a reconnect shows
            // only once it has lasted) pushes the search field up out of sight.
            // A search that found nothing says what is offline itself, but only the capsule can pair again.
            if showsCapsule, !nothingFound || needsPairing {
                Section { ConnectionCapsule().capsuleRow() }
            }
            if root.reviewing {
                // The demo's way out, above its sample sessions, so it never passes for a real Mac's list.
                Button("Leave Demo", systemImage: "rectangle.portrait.and.arrow.right") { root.leaveDemo() }
                    .buttonStyle(.glass)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            if showsNotificationsCard {
                NotificationsCard { withAnimation(Motion.smooth(reduceMotion)) { notificationsCardDone = true } }
                    .modifier(SetupCard())
                    .rowTypeSize()
            }
            if showsNotificationsOff {
                NotificationsOffSection { withAnimation(Motion.smooth(reduceMotion)) { notificationsOffDone = true } }
                    .rowTypeSize()
            }
            IncidentBanner(macs: root.visible)
            if everyMac {
                // A search lists only the computers it found something on; what it couldn't search is said under them.
                ForEach(root.macs.filter { !searchingText || matches($0) }, id: \.macID) { mac in
                    MacSessions(query: query, header: true) { showsMac = MacPick(id: mac.macID) }
                        .environment(mac)
                }
            } else {
                MacSessions(query: query, header: false) {}
                    .environment(model)
            }
            if searchingText { EarlierSection(query: query, search: earlier, matched: !noMatches) }
        }
        .modifier(SystemTypeSize())
        .modifier(SessionListStyle())
        // A hard edge under the bar: a pinned header meets it flush, with no band of rows showing through between them.
        .scrollEdgeEffectStyle(.hard, for: .top)
        // Always in view under the title: with no magnifier in the bar, search is found where it is, not by pulling down.
        .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always))
        .task(id: [query] + root.visible.map { "\($0.macID):\(EarlierSearch.asks($0))" }) { await earlier.run(query, macs: root.visible) }
        .modifier(ConnectionClocks(macs: root.visible, now: $earlier.now))
        #if DEBUG
        .task { if let search = LaunchLinks.search { query = search } }
        #endif
        .onChange(of: keys?.search == true, initial: true) { _, asked in
            guard asked else { return }
            searching = true
            keys?.search = false
        }
        .environment(\.defaultMinListRowHeight, 28)
        .animation(Motion.move(reduceMotion), value: layout)
        .task(id: scenePhase) {
            notificationsUndetermined = await NotificationsCard.undetermined()
            notificationsDenied = await NotificationsCard.denied()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await clock.run()
        }
        .environment(clock)
        .animation(Motion.smooth(reduceMotion), value: showsCapsule)
        .navigationTitle("Sessions")
        .overlay {
            if nothingFound {
                NothingFound(query: query, search: earlier)
            } else if noMatches {
                EmptyView()
            } else if everyMac {
                if root.macs.allSatisfy({ $0.listsNothing && $0.mac.said == .live }) {
                    NoSessionsRunning(canStart: canStart, macs: root.macs) { keys?.newSession += 1 }
                }
            } else if model.coversAsleep {
                ContentUnavailableView {
                    Label("\(model.mac.name) Is Asleep", systemImage: "moon.zzz")
                } actions: {
                    if model.link != nil {
                        Button(ConnectionNotice.Action.tryAgain.title) {
                            MacFixEffect.reconnect.run(on: model, open: { _ in }, pairAgain: {})
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
                .background(Color(.systemGroupedBackground))
            } else if case .offline(let reason) = model.mac.said, reason.needsPairing, model.sessions.sessions.isEmpty {
                PairAgainView(reason: reason, mac: model.mac.name)
                    .background(Color(.systemGroupedBackground))
            } else if model.listsNothing, model.mac.said == .live {
                NoSessionsRunning(canStart: model.tools.can(.hosted), macs: [model]) { keys?.newSession += 1 }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { MacsMenu(namesState: false) }
            // The chip has the bar's width beside History and Settings: the small title would be cut to "Sessi…" whenever it
            // grows, and the large one and the tab already name the screen. VoiceOver still hears it as the heading.
            ToolbarItem(placement: .principal) {
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityElement()
                    .accessibilityLabel("Sessions")
                    .accessibilityAddTraits(.isHeader)
            }
            ToolbarItem(placement: .topBarTrailing) { SheetButton(sheet: .history) }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) { SheetButton(sheet: .settings) }
        }
        .refreshable {
            await withTaskGroup { group in
                for mac in root.visible {
                    guard let engine = mac.link?.engine else { continue }
                    group.addTask {
                        await engine.reconnectNow()
                        try? await engine.refresh()
                    }
                }
            }
            await withTaskGroup(of: Void.self) { group in
                for mac in root.visible {
                    group.addTask { await mac.tools.loadMoves() }
                    group.addTask { await mac.tools.loadPast() }
                }
            }
        }
        .macPanel(isPresented: Binding { showsMac != nil } set: { if !$0 { showsMac = nil } }, focus: showsMac?.id)
        .sessionActions()
        .environment(model)
        .accessibilityRotor("Needs you", entries: root.visible.flatMap { $0.sessions.rows(.needsYou) }, entryID: \.id, entryLabel: \.title)
    }


    private var layout: [String] {
        root.visible.flatMap { mac in
            [SessionPhase.needsYou, .working, .ready, .idle].flatMap { phase in
                mac.sessions.sorted((phase == .working ? mac.bootingRows : []) + mac.sessions.listed(phase)).map {
                    "\(mac.macID)/\(mac.tools.snooze(of: $0) != nil ? "snoozed" : mac.tools.isPinned($0) ? "pinned" : "\(phase)")/\(mac.sessions.listID($0))"
                }
            }
        }
    }

    private var searchingText: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var noMatches: Bool { searchingText && !root.visible.contains(where: matches) }

    /// Nothing in the list and nothing earlier: `NothingFound` has the list's place.
    private var nothingFound: Bool { noMatches && earlier.rows(query, macs: root.visible).isEmpty }

    private func matches(_ mac: AppModel) -> Bool {
        mac.sessions.sessions.contains { mac.sessions.matches($0, query) }
            || mac.tools.unlisted(in: mac.sessions.sessions).contains { MacSessions.matches($0, query, prompt: mac.transcripts.firstPrompts[$0.name]?.text) }
            || mac.movedRows.contains { MovedSection.matches($0, query) } || mac.standbyRows.contains { StandbySection.matches($0, query) }
    }
}

struct MacPick: Identifiable {
    let id: String
}

extension AppModel {
    /// No session, starting session, move or standby copy for the list to show.
    var listsNothing: Bool { sessions.sessions.isEmpty && tools.unlisted(in: []).isEmpty && movedRows.isEmpty && standbyRows.isEmpty }

    /// Only an empty list gives way to the asleep page: sessions already loaded stay readable under the asleep banner.
    var coversAsleep: Bool { mac.said == .offline(.macAsleep) && listsNothing }
}

private struct MacSessions: View {
    let query: String
    let header: Bool
    let status: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions
    @State private var snoozedExpanded = false

    private var faded: Bool { model.mac.showsCached }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    static func matches(_ hosted: HostedSession, _ query: String, prompt: String?) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            [hosted.project, prompt, hosted.agent.title].compactMap { $0 }.contains { $0.localizedStandardContains(word) }
        }
    }

    private func shown(_ session: RemoteSession) -> Bool {
        !model.tools.isPinned(session) && model.tools.snooze(of: session) == nil && model.sessions.matches(session, query) && !model.tools.moves.isLeaving(session)
    }

    var body: some View {
        content
            .environment(\.rowContext, RowContext(model.sessions.sessions))
            .environment(\.rowsFaded, faded)
    }

    @ViewBuilder private var content: some View {
        if header {
            Section {
                ConnectionCapsule().capsuleRow()
                if model.listsNothing, model.mac.said == .live {
                    Text("No sessions running").foregroundStyle(.secondary)
                }
            } header: {
                Button(action: status) {
                    HStack(spacing: 6) {
                        ConnectionDot(state: model.mac.said, tried: model.mac.lastTriedAt)
                        Text(model.mac.name).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                        if let label = model.mac.tagLabel {
                            MacTagBadge(label: label, color: model.mac.tagColor)
                        } else if let color = model.mac.tagColor {
                            MacColorDot(color: color)
                        }
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel([model.mac.name, model.mac.tagLabel ?? "", model.mac.status].filter { !$0.isEmpty }.joined(separator: ", "))
                .accessibilityHint("Shows \(model.mac.kind.the(model.mac.name))'s status")
                .pinnedHeader()
            }
            .headerProminence(.increased)
        }
        UpdateMacBanner()
        pinnedSection
        ForEach([SessionPhase.needsYou, .working, .ready], id: \.self) { phase in
            let groups = model.sessions.groups(phase, leading: phase == .working ? model.bootingRows : [], where: shown)
            if !groups.allSatisfy(\.rows.isEmpty) {
                Section {
                    ForEach(groups, id: \.title) { group in
                        let headed = group.title != nil && groups.count > 1
                        if let title = group.title, headed {
                            ProjectSubheader(title: title, grouping: model.sessions.groupBy)
                        }
                        let nodes = SessionLineage.group(group.rows, id: { $0.id }, parentID: { $0.parentSessionID })
                        ForEach(nodes.map { (id: model.sessions.listID($0.item), node: $0) }, id: \.id) { entry in
                            SessionLink(session: entry.node.item, under: headed ? model.sessions.groupBy : .none, hold: model.sessions.held[entry.node.item.id])
                            if !entry.node.children.isEmpty {
                                LineageDisclosureRow(children: entry.node.children, under: headed ? model.sessions.groupBy : .none)
                            }
                        }
                    }
                } header: {
                    PhaseHeader(title: phase.title, count: groups.reduce(0) { $0 + $1.rows.count },
                                tint: phase == .needsYou && !faded ? Color.amberText : Color(.secondaryLabel))
                }
            }
        }
        idleSection
        snoozedSection
        MovedSection(query: query)
        StandbySection(query: query)
    }

    private var pinned: [RemoteSession] {
        [SessionPhase.needsYou, .working, .ready, .idle].flatMap { model.sessions.sorted(model.sessions.rows($0)) }
            .filter { model.tools.isPinned($0) && model.tools.snooze(of: $0) == nil && model.sessions.matches($0, query) && !model.tools.moves.isLeaving($0) }
    }

    @ViewBuilder private var snoozedSection: some View {
        let snoozed = [SessionPhase.working, .ready, .idle].flatMap { model.sessions.sorted(model.sessions.rows($0)) }
            .filter { model.tools.snooze(of: $0) != nil && model.sessions.matches($0, query) && !model.tools.moves.isLeaving($0) }
        if !snoozed.isEmpty {
            Section {
                DisclosureGroup(isExpanded: searching ? .constant(true) : $snoozedExpanded) {
                    ForEach(snoozed) { SessionLink(session: $0) }
                } label: {
                    Text("^[\(snoozed.count) snoozed session](inflect: true)")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var pinnedSection: some View {
        let pinned = pinned
        if !pinned.isEmpty {
            Section {
                ForEach(pinned) { SessionLink(session: $0) }
            } header: {
                PhaseHeader(title: "Pinned", count: pinned.count)
            }
        }
    }

    @ViewBuilder private var idleSection: some View {
        let idle = model.sessions.rows(.idle).filter(shown)
        if !idle.isEmpty {
            Section {
                DisclosureGroup(isExpanded: searching ? .constant(true) : Bindable(model.sessions).idleExpanded) {
                    ForEach(model.sessions.groups(.idle, where: shown), id: \.title) { group in
                        if let title = group.title { ProjectSubheader(title: title, grouping: model.sessions.groupBy) }
                        ForEach(group.rows) { SessionLink(session: $0, under: group.title == nil ? .none : model.sessions.groupBy) }
                    }
                    // The group's fill below is its own row's alone.
                    .listRowBackground(Color?.none)
                } label: {
                    Text("^[\(idle.count) idle session](inflect: true)")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(QuitIdleConfirmation(actions: actions, model: model, row: model.macID))
                }
                // Held as a session's row is while its Quit asks, so the question stays tied to the row.
                .listRowBackground(QuitIdleConfirmation.shows(actions.quittingIdle, row: model.macID) ? Color(.systemFill) : nil)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if !searching { QuitIdleButton(title: "Quit Idle", swipe: true, listed: idle, inRow: true) }
                }
                .contextMenu { if !searching { QuitIdleButton(title: "Quit Idle…", listed: idle, inRow: true) } }
            }
        }
    }
}

private struct StartingRow: View {
    let hosted: HostedSession
    let prompt: String?; @Environment(AppModel.self) private var model
    @Environment(\.rowsFaded) private var faded

    var body: some View {
        HStack(alignment: .top, spacing: Space.s) {
            StatusGlyph(.working, moving: !faded)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    Text(prompt ?? hosted.project).font(.body.weight(.semibold)).lineLimit(2)
                    Spacer(minLength: Space.xs)
                    RowTimeText(glyph: .working, since: Date(timeIntervalSince1970: hosted.createdAt), live: !faded)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(["Starting", hosted.project, hosted.macAttached ? "Tab on \(model.mac.kind.isMac ? "Mac" : model.mac.name)" : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Starting, \(prompt ?? hosted.project), \(hosted.agent.title) in \(hosted.project)")
    }
}

struct SessionLink: View {
    let session: RemoteSession
    var under: GroupBy = .none
    /// Its answer held in place, as the list had it when it last drew the row: a row leaving keeps it to the end.
    var hold: AnswerHold?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if model.sessions.session(session.id) == nil, let name = session.hosted, let hosted = model.tools.hosted[name] {
            SidebarLink(Route.starting(name, mac: model.macID)) {
                StartingRow(hosted: hosted, prompt: model.transcripts.firstPrompts[name]?.text)
                    .rowTypeSize()
            }
            .navigationLinkIndicatorVisibility(.hidden)
            .id(session.rowID)
        } else {
            // Held as a tapped row is while its Quit dialog asks, so the question stays tied to it.
            SidebarLink(Route.session(session.id, mac: model.macID), held: QuitConfirmation.shows(actions.quitting, row: session.id)) {
                SessionRow(session: session, under: under, frozen: hold)
                    .rowTypeSize()
            }
            // The row's own trailing time and gauge need the width more than a chevron says it opens.
            .navigationLinkIndicatorVisibility(.hidden)
            .id(session.rowID)
        }
    }
}

struct ProjectSubheader: View {
    let title: String
    let grouping: GroupBy

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: grouping == .project ? "folder" : "person.crop.circle").imageScale(.small)
            Text(title)
        }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .listRowInsets(EdgeInsets(top: Space.s, leading: Space.m, bottom: Space.xxs, trailing: Space.m))
            .listRowSeparator(.hidden, edges: .bottom)
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .accessibilityAddTraits(.isHeader)
    }
}

struct BannerRow: View {
    let symbol: String
    let text: String
    var age: String?

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                if let age { Text(age).font(.footnote).foregroundStyle(.tertiary) }
            }
        } icon: {
            Image(systemName: symbol)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

struct PairAgainView: View {
    let reason: MacConnection.Offline
    let mac: String
    @State private var pairing = false

    var body: some View {
        ContentUnavailableView {
            Label(reason == .keyChanged ? "New Security Key" : "Removed from \(mac)",
                  systemImage: reason == .keyChanged ? "key.slash" : "iphone.slash")
        } description: {
            Text(reason.message(mac: mac))
        } actions: {
            Button("Pair Again") { pairing = true }
                .buttonStyle(.glassProminent)
        }
        .pairAgain($pairing, mac: mac)
    }
}

extension View {
    /// Pair Again goes straight to the scanner. The old pairing stays, stale, until the new one succeeds and `replaces` it on the Mac.
    func pairAgain(_ isPresented: Binding<Bool>, mac: String) -> some View {
        modifier(PairAgainCover(isPresented: isPresented, mac: mac))
    }
}

private struct PairAgainCover: ViewModifier {
    @Binding var isPresented: Bool
    let mac: String

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $isPresented) {
            ScannerScreen(title: "Pair Again with \(mac)")
        }
    }
}

/// A computer's connection beside its name, in a shape of its own for each state so none is told by colour alone: a green
/// dot live, the reconnect's arrows (still, at this size) while it's on its way back, and an exclamation mark once it's
/// out of reach, as the capsule turns to "Can't reach" then.
struct ConnectionDot: View {
    let state: MacConnection.State
    /// When Try Now was last pressed for it: the dot turns to the arrows as the capsule does.
    var tried: Date?
    @State private var now = Date.now

    enum Shape: Equatable { case live, trying, away }

    static func shape(_ state: MacConnection.State, now: Date, tried: Date? = nil) -> Shape {
        if state == .live { return .live }
        return ConnectionNotice.isTrying(state, now: now, tried: tried) ? .trying : .away
    }

    var body: some View {
        Group {
            switch Self.shape(state, now: now, tried: tried) {
            case .live: Circle().fill(.green).frame(width: 8, height: 8)
            case .trying:
                Image(systemName: ConnectionNotice.tryingSymbol)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
            case .away:
                Image(systemName: "exclamationmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .red)
                    .font(.system(size: 11, weight: .semibold))
            }
        }
        .accessibilityHidden(true)
        .modifier(ConnectionClock(state: state, tried: tried, now: $now))
    }
}

private struct NeedsMac: ViewModifier {
    /// A session row's Allow and Deny: off, they fade with the rows they sit on.
    let fades: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.rowsFaded) private var rowsFaded
    @State private var now = Date.now

    private var tried: Date? { model.mac.lastTriedAt }

    func body(content: Content) -> some View {
        let state = model.mac.state
        let off = !ConnectionNotice.takesAnswers(state, now: now, tried: tried)
        hinted(content.disabled(off), off ? hint(state) : nil)
            // While they still answer they look it, on rows that have faded.
            .faded(fades && off && rowsFaded)
            .modifier(ConnectionClock(state: state, tried: tried, now: $now))
    }

    @ViewBuilder private func hinted(_ content: some View, _ hint: String?) -> some View {
        if let hint { content.accessibilityHint(hint) } else { content }
    }

    private func hint(_ state: MacConnection.State) -> String {
        if case .offline(let reason) = state { return reason.message(mac: model.mac.name) }
        return MacConnection.Offline.macUnreachable.message(mac: model.mac.name)
    }
}

extension View {
    /// Off while the Mac can't take what it does: offline, or out of reach past a reconnect's first seconds
    /// (`ConnectionNotice.takesAnswers`), as the capsule says. `fades`: also faded on a faded list.
    func needsMac(fades: Bool = false) -> some View { modifier(NeedsMac(fades: fades)) }
}
