import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

struct RootView: View {
    @Environment(AppRoot.self) private var root
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.paired {
                MainTabs()
            } else {
                WelcomeView()
            }
        }
        .id(root.epoch)
        .onAppear { Launch.drawn() }
    }
}

enum AppTab: Hashable { case sessions, accounts }

enum AppSheet: String, Identifiable {
    case settings, history
    var id: String { rawValue }
}

struct LinkLanding: Equatable {
    var tab: AppTab
    var sessions: [Route]?
    var accounts: [Route]?
    var sheet: AppSheet?
    /// Into the list's search field.
    var searching = false
}

extension EnvironmentValues {
    @Entry var showSheet: ((AppSheet) -> Void)?
}

struct SheetButton: View {
    let sheet: AppSheet
    @Environment(\.showSheet) private var show

    var body: some View {
        Button(sheet == .settings ? "Settings" : "History", systemImage: sheet == .settings ? "gearshape" : "clock.arrow.circlepath") { show?(sheet) }
    }
}

extension DeepLink {
    func landing(mac current: String) -> LinkLanding {
        switch self {
        case .session(let id, let mac), .compose(let id, let mac): LinkLanding(tab: .sessions, sessions: [.session(id, mac: mac)])
        case .request: LinkLanding(tab: .sessions)
        case .mac: LinkLanding(tab: .sessions, sessions: [])
        case .accounts: LinkLanding(tab: .accounts)
        case .account(let id): LinkLanding(tab: .accounts, accounts: [.account(id, mac: current)])
        case .search: LinkLanding(tab: .sessions, sessions: [], searching: true)
        case .history: LinkLanding(tab: .sessions, sheet: .history)
        case .settings: LinkLanding(tab: .sessions, sheet: .settings)
        }
    }
}

enum DeepLink: Equatable {
    case session(SessionKey, mac: String), mac(String), accounts, account(String), search, history, settings
    /// `session` and `sent` are nil in a link from before they were carried.
    case request(RequestID, mac: String, session: SessionKey? = nil, sent: Timestamp? = nil)
    case compose(SessionKey, mac: String)

    var targetMac: String? {
        switch self {
        case .session(_, let mac), .compose(_, let mac), .request(_, let mac, _, _), .mac(let mac): mac
        case .accounts, .account, .search, .history, .settings: nil
        }
    }

    init?(_ url: URL) {
        guard url.scheme == "sidea-remote", let host = url.host() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        switch host {
        case "session" where parts.count == 2: self = .session(parts[1], mac: parts[0])
        case "compose" where parts.count == 2: self = .compose(parts[1], mac: parts[0])
        case "mac" where parts.count == 1: self = .mac(parts[0])
        case "request" where parts.count == 2:
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
            self = .request(parts[1], mac: parts[0], session: value("session"), sent: value("sent").flatMap(Timestamp.init))
        case "accounts" where parts.count == 1: self = .account(parts[0])
        case "accounts": self = .accounts
        case "search": self = .search
        case "history": self = .history
        case "settings": self = .settings
        default: return nil
        }
    }
}

enum LinkAction: Equatable {
    case openDemo, confirmDemo, pair(PairingClient.Invitation), deep(DeepLink), none

    static func of(_ url: URL, pairedMacs: Int) -> LinkAction {
        if ReviewDemo.matches(url) { return pairedMacs == 0 ? .openDemo : .confirmDemo }
        if let invitation = PairingLink.invitation(url) { return .pair(invitation) }
        return DeepLink(url).map(LinkAction.deep) ?? .none
    }
}

extension View {
    func demoConfirmation(isPresented: Binding<Bool>, open: @escaping () -> Void) -> some View {
        alert("Open the Demo?", isPresented: isPresented) {
            Button("Open Demo", role: .destructive, action: open)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your \(PairedMac.all().map(\.endpoint.kind).shared.plural) disconnect until you leave the demo.")
        }
    }
}

@Observable
final class ApprovalPresenter {
    nonisolated deinit {}

    var request: RemoteRequest?
    var note: NoteTarget?
}

struct NoteTarget: Identifiable, Hashable {
    let session: SessionKey
    var delivery: Delivery? = .nextStep
    /// The Mac a link named: one that hasn't listed the session yet still owns it.
    var mac: String?
    var id: SessionKey { session }
}

extension AppRoot {
    func model(for note: NoteTarget) -> AppModel? {
        note.mac.flatMap(model(for:)) ?? model(owning: note.session)
    }
}

extension DeepLink {
    /// What a link leaves the tabs waiting for: its request, when that hasn't arrived yet. A link opened after it takes
    /// its place, so a request arriving late never pulls the screen from where the person went since.
    func awaiting(_ arrived: (RequestID, _ mac: String) -> Bool) -> DeepLink? {
        guard case .request(let id, let mac, _, _) = self, !arrived(id, mac) else { return nil }
        return self
    }
}

struct MainTabs: View {
    @Environment(AppRoot.self) private var root
    @Environment(AppModel.self) private var model
    @State private var tab: AppTab = .sessions
    @State private var sessionsPath: [Route] = []
    @State private var accountsPath: [Route] = []
    @State private var settingsPath: [SettingsPage] = []
    @State private var showsNewSession = false
    @State private var sheet: AppSheet?
    @State private var approvals = ApprovalPresenter()
    @State private var linked: PairingTarget?
    @State private var awaited: DeepLink?
    @State private var askingDemo = false
    @Environment(KeyRequests.self) private var keys
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sessionsZoom
    @Namespace private var accountsZoom
    @Namespace private var historyZoom
    @Namespace private var composeZoom

    var body: some View {
        TabView(selection: $tab) {
            Tab("Sessions", systemImage: "rectangle.stack", value: .sessions) {
                AdaptiveSessions(path: $sessionsPath, openWaiting: { show($0) }) {
                    NavigationStack(path: $sessionsPath) {
                        SessionsView()
                            .callBar()
                            .routeDestinations(path: sessionsPath)
                    }
                }
                .environment(\.zoomNamespace, sessionsZoom)
            }
            .badge(root.macs.map(\.waitingCount).reduce(0, +))

            Tab("Accounts", systemImage: "gauge.with.dots.needle.67percent", value: .accounts) {
                NavigationStack(path: $accountsPath) {
                    AccountsView()
                        .callBar()
                        .routeDestinations(path: accountsPath)
                }
                .environment(\.zoomNamespace, accountsZoom)
                .readableColumn()
            }
        }
        .callCover(root)
        .overlay(alignment: .bottomTrailing) {
            ZStack {
                if showsCompose {
                    ComposeButton()
                        .matchedTransitionSource(id: NewSessionSheet.zoomID, in: composeZoom)
                        .padding(.trailing, ComposeButton.inset)
                        .padding(.bottom, ComposeButton.lift)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
                }
            }
            .animation(Motion.snappy(reduceMotion), value: showsCompose)
            .ignoresSafeArea(.keyboard)
        }
        // An iPad window widened past compact keeps the tab bar it had: in the navigation row, over the session's
        // title. Leaving the tab and coming straight back lays the bar out in its own row, as at launch, and unlike
        // building the tab view again it keeps every tab's pages, sheets, terminal and drafts.
        .onChange(of: endedIndex) { _, index in
            if let index { sessionsPath = Array(sessionsPath[..<index]) }
        }
        .onChange(of: width) {
            guard UIDevice.current.userInterfaceIdiom == .pad else { return }
            let current = tab
            tab = current == .sessions ? .accounts : .sessions
            Task { @MainActor in tab = current }
        }
        .environment(\.windowIsRegular, width == .regular)
        .environment(\.showSheet) { sheet = $0 }
        .sheet(item: $sheet, onDismiss: { settingsPath = [] }) { sheet in
            switch sheet {
            case .settings:
                NavigationStack(path: $settingsPath) { SettingsView() }
                    .environment(root.current)
            case .history:
                NavigationStack {
                    HistoryView()
                        .routeDestinations()
                        // Inline like the other sheets', and the same with one Mac as with several.
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close", systemImage: "xmark") { self.sheet = nil }.keyboardShortcut(.cancelAction)
                            }
                            // Trailing, where Done was: leading, it sat in front of the close button.
                            if root.macs.count > 1 {
                                ToolbarItem(placement: .topBarTrailing) { MacsMenu() }
                            }
                        }
                        .environment(root.current)
                }
                .environment(\.zoomNamespace, historyZoom)
                .environment(\.keepsTabBar, true)
                .environment(approvals)
            }
        }
        .environment(\.openSession) { route in
            sheet = nil
            tab = .sessions
            sessionsPath = [route]
        }
        .tabBarMinimizeBehavior(.never)
        // A session's page shows them as a count in its own bar, not a capsule under its composer.
        .environment(\.waitingElsewhere, accessoryRequests)
        .environment(\.zoomNamespace, sessionsZoom)
        .environment(approvals)
        .sheet(item: Bindable(approvals).request) { request in
            ApprovalSheet(request: request)
                .environment(root.model(answering: request.id) ?? request.sessionID.flatMap(root.model(owning:)) ?? model)
                .environment(\.zoomNamespace, sessionsZoom)
        }
        .sheet(item: Bindable(approvals).note) { target in
            ComposerSheet(sessionID: target.session, delivery: target.delivery)
                .environment(root.model(for: target) ?? model)
        }
        // A phone's New Session is a page of its own, grown from the compose button, that becomes the session's page;
        // a wider window keeps it a sheet over the split view.
        .sheet(isPresented: newSession(regular: true)) { newSession }
        .fullScreenCover(isPresented: newSession(regular: false)) {
            newSession.navigationTransition(.zoom(sourceID: NewSessionSheet.zoomID, in: composeZoom))
        }
        .onChange(of: keys.newSession) { if root.canStartSession { showsNewSession = true } }
        .onOpenURL(perform: open)
        #if DEBUG
        .task {
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "--open-session"), index + 1 < arguments.count else { return }
            let id = ["sync": DemoData.ID.syncTest, "cache": DemoData.ID.cache, "ship": DemoData.ID.ship, "postgres": DemoData.ID.postgres][arguments[index + 1]] ?? DemoData.ID.lan
            try? await Task.sleep(for: .milliseconds(400))
            if arguments.contains("--compose-sheet") { approvals.note = NoteTarget(session: id) } else { sessionsPath = [.session(id, mac: root.model.macID)] }
        }
        #endif
        .task(id: awaited) { await awaitRequest() }
        .onChange(of: inFront, initial: true) { InFront.current = $1 }
        .fullScreenCover(item: $linked) { PairingScreen(invitation: $0.invitation) }
        .demoConfirmation(isPresented: $askingDemo) { root.openDemo(review: true) }
        .onAppear { keys.actions = commands }
        .onDisappear { keys.actions = nil }
        #if DEBUG
        .task {
            if let url = LaunchLinks.url { open(url) }
            if LaunchLinks.newSession { keys.newSession += 1 }
        }
        #endif
    }

    private func newSession(regular: Bool) -> Binding<Bool> {
        Binding { showsNewSession && (width == .regular) == regular } set: { showsNewSession = $0 }
    }

    /// Started, the session's page goes under New Session and New Session goes, in one step without animation on a phone:
    /// the page it showed last is the page put under it, so nothing moves. Left with Back while it started, the session
    /// is only a row in the list: the person has gone elsewhere.
    private var newSession: some View {
        NewSessionSheet { hosted, mac in
            guard showsNewSession else { return }
            var swap = Transaction()
            swap.disablesAnimations = width != .regular
            withTransaction(swap) {
                tab = .sessions
                sessionsPath = [.starting(hosted.name, mac: mac.macID)]
                showsNewSession = false
            }
        }
        .environment(model)
        .environment(\.windowIsRegular, width == .regular)
    }

    /// The first page of a session this phone just quit: that page and whatever is pushed over it go, back to the list.
    private var endedIndex: Int? {
        GoneSessions.firstEnded(in: sessionsPath) { id, mac in root.model(for: mac)?.sessions.ended.contains(id) == true }
    }

    private var commands: RemoteCommandActions {
        RemoteCommandActions(
            canStart: { root.canStartSession },
            newSession: { tab = .sessions; keys.newSession += 1 },
            show: { tab = $0 },
            sheet: { sheet = $0 },
            search: search,
            previousSession: { openNeighbor(step: -1) },
            nextSession: { openNeighbor(step: 1) })
    }

    /// Into the list's search field, from wherever the window is: a phone goes back to the list to show it.
    private func search() {
        tab = .sessions
        sheet = nil
        if width != .regular { sessionsPath = [] }
        keys.search = true
    }

    private func openNeighbor(step: Int) {
        let current = SplitPath.selection(sessionsPath, session: root.session(hosted:mac:))
        guard let route = SplitPath.neighbor(of: current, in: root.sidebarOrder, step: step) else { return }
        tab = .sessions
        sessionsPath = [route]
    }

    /// `sidea-remote://session/<mac>/<id>`, `request/<mac>/<rid>`, `mac/<mac>`, `accounts`, `accounts/<id>`, `search`, `history`, `settings`. Notifications,
    /// widgets and the Live Activity resolve to these too.
    private func open(_ url: URL) {
        let link: DeepLink
        switch root.action(for: url) {
        case .openDemo: return root.openDemo(review: true)
        case .confirmDemo: return askingDemo = true
        case .pair(let invitation): return linked = PairingTarget(invitation: invitation)
        case .deep(let deep): link = deep
        case .none: return
        }
        if let target = link.targetMac, root.model(for: target) == nil { return }
        let landing = link.landing(mac: model.macID)
        tab = landing.tab
        sheet = landing.sheet
        if let path = landing.sessions { sessionsPath = path }
        if let path = landing.accounts { accountsPath = path }
        if landing.searching { keys.search = true }
        awaited = link.awaiting { id, mac in root.model(for: mac)?.requests.request(id) != nil }
        switch link {
        case .request(let id, let mac, let session, _):
            if let request = root.model(for: mac)?.requests.request(id) {
                show(request, mac: mac)
            } else if let session, root.model(for: mac)?.sessions.session(session) != nil {
                show(session, mac: mac)
            } else {
                // The list says whether that computer can be reached.
                sessionsPath = []
                if root.shown != nil { root.shown = mac }
            }
        case .mac(let id):
            if root.macs.count > 1, root.model(for: id) != nil { root.shown = id }
        case .compose(let session, let mac):
            root.takeNotificationDrafts()
            if root.model(for: mac) != nil { approvals.note = NoteTarget(session: session, delivery: nil, mac: mac) }
        default: break
        }
    }

    /// A request with a session opens that session's page, pushed as any page is, where the request waits over the
    /// composer: the page is its one presentation, with no sheet over it. One without a session opens in the sheet.
    private func show(_ request: RemoteRequest, mac: String) {
        guard let session = request.sessionID else {
            if !request.isQuestion { approvals.request = request }
            return
        }
        show(session, mac: mac)
    }

    private func show(_ session: SessionKey, mac: String) {
        let route = Route.session(session, mac: mac)
        guard sessionsPath.last != route else { return }
        if sessionsPath.isEmpty || RootLayout.of(idiom: UIDevice.current.userInterfaceIdiom, width: width) == .split {
            sessionsPath = [route]
        } else {
            sessionsPath.append(route)
        }
    }

    private func awaitRequest() async {
        guard case .request(let id, let mac, let session, let sent) = awaited, let model = root.model(for: mac) else { return }
        let path = sessionsPath, opened = Date.now
        guard let fate = await model.fate(of: id), !Task.isCancelled else { return }
        awaited = nil
        // Gone elsewhere meanwhile: nothing pulls the screen from there.
        guard tab == .sessions, !covered, sessionsPath == path else { return }
        switch fate {
        case .open(let request): show(request, mac: mac)
        case .settled(let why):
            if let session, model.sessions.session(session) != nil {
                show(session, mac: mac)
                model.transcripts.sought[session] = AskedStep(request: id, sent: sent, opened: opened)
            } else {
                sessionsPath = []
            }
            Pill.show(RequestFate.pill(why))
        }
    }

    private func show(_ request: RemoteRequest) {
        if request.isQuestion, let session = request.sessionID {
            tab = .sessions
            sessionsPath = [.session(session, mac: root.model(answering: request.id)?.macID ?? model.macID)]
        } else {
            approvals.request = request
        }
    }

    /// Only where the tab bar is: a pushed page hides the bar, and the wide layout has its own button in the list's column.
    private var showsCompose: Bool {
        guard root.canStartSession, RootLayout.of(idiom: UIDevice.current.userInterfaceIdiom, width: width) != .split else { return false }
        return (tab == .sessions ? sessionsPath : accountsPath).isEmpty
    }

    /// For a notification that comes while the app is in front (`ForegroundPresentation`).
    private var inFront: InFront {
        InFront(screen: InFront.screen(tab: tab, path: sessionsPath, covered: covered, listMacs: root.visible.map(\.macID)),
                sheet: approvals.request?.id, calling: root.calls.current != nil,
                demoMacs: root.model.isDemo ? Set(root.macs.map(\.macID)) : [])
    }

    /// Something lies over the tabs.
    private var covered: Bool { sheet != nil || showsNewSession || approvals.request != nil || approvals.note != nil || linked != nil }

    private var accessoryRequests: [RemoteRequest] {
        guard tab == .sessions, RootLayout.of(idiom: UIDevice.current.userInterfaceIdiom, width: width) != .split else { return [] }
        return WaitingCapsule.compact(root.waiting, path: sessionsPath)
    }
}

enum WaitingCapsule {
    /// A session's own page already shows what it asks, so the capsule offers what the others ask.
    static func requests(_ waiting: [RemoteRequest], besides open: SessionKey?) -> [RemoteRequest] {
        guard let open else { return waiting }
        return waiting.filter { $0.sessionID != open }
    }

    /// Over a session's page only: at a tab's root the Sessions badge and the list's own row say it, and the bar there has the
    /// compose button beside it.
    static func compact(_ waiting: [RemoteRequest], path: [Route]) -> [RemoteRequest] {
        guard case .session(let open, _)? = path.last else { return [] }
        return requests(waiting, besides: open)
    }

    /// Under the iPad's list, beside the session open in the detail column.
    static func split(_ waiting: [RemoteRequest], selected: Route?) -> [RemoteRequest] {
        guard case .session(let open, _)? = selected else { return waiting }
        return requests(waiting, besides: open)
    }
}

struct WaitingAccessory: View {
    @Environment(AppRoot.self) private var root
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let waiting: [RemoteRequest]
    let open: (RemoteRequest) -> Void

    var body: some View {
        if let first = waiting.first {
            Button {
                open(first)
            } label: {
                HStack(spacing: Space.xs) {
                    Circle().fill(Color.amber).frame(width: 8, height: 8)
                    Text(first.accessoryTitle)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .id(first.id)
                        .transition(.opacity)
                    Spacer(minLength: Space.xs)
                    if waiting.count > 1 {
                        Text("+\(waiting.count - 1)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText(value: Double(waiting.count)))
                    }
                }
                .animation(Motion.smooth(reduceMotion), value: waiting.map(\.id))
                .padding(.horizontal, Space.m)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .zoomSource("request-\(first.id)")
            .accessibilityLabel("\(first.sessionID.flatMap { root.model(owning: $0)?.sessions.session($0) }?.title ?? first.title) needs you: \(first.accessoryTitle)" + (waiting.count > 1 ? ", and \(waiting.count - 1) more" : ""))
            .accessibilityHint(first.isQuestion ? "Opens the session" : "Opens the request")
        }
    }
}

extension RemoteRequest {
    var accessoryTitle: String {
        switch action {
        case .question(let questions): RequestText.visible(questions.first?.question ?? headline)
        case .command(let command): RequestText.visible("\(headline) · \(command)")
        case .plan: RequestText.visible(headline)
        default: RequestText.visible(detailFile.isEmpty || headline.contains(detailFile) ? headline : "\(headline) · \(detailFile)")
        }
    }

    /// On a session's row, where a swipe allows it: then all of it, never only a file's last name.
    var rowTitle: String {
        guard allowsFromRow else { return accessoryTitle }
        return switch action {
        case .read(let path): RequestText.visible("Read \(path.abbreviatingHome)")
        case .fetch(let url): RequestText.visible("Fetch \(url)")
        case .search(let query): RequestText.visible("Search \(query)")
        default: accessoryTitle
        }
    }

    private var detailFile: String { (detail as NSString).lastPathComponent }

    var isQuestion: Bool { if case .question = action { true } else { false } }
}
