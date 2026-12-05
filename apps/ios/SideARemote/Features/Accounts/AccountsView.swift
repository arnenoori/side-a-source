import SideAProtocol
import SideARemoteShared
import SwiftUI

struct AccountsView: View {
    @Environment(AppRoot.self) private var root
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var revealed = false

    var body: some View {
        let macs = root.visible
        TimelineView(.periodic(from: .now, by: 60)) { context in
            List {
                IncidentBanner(macs: macs)
                if macs.count > 1 {
                    ForEach(macs, id: \.macID) { mac in
                        MacAccounts(now: context.date, header: true).environment(mac)
                    }
                } else {
                    MacAccounts(now: context.date, header: false).environment(root.current)
                }
            }
            .listStyle(.insetGrouped)
            // A regular-width list keeps its cards to a readable width, in from the large title; this lines them up on iPad.
            .contentMargins(.horizontal, horizontalSizeClass == .regular ? Space.l : nil, for: .scrollContent)
            .navigationSubtitle(Self.freshness(macs, now: context.date) ?? "")
        }
        .environment(\.ringReveal, reduceMotion || revealed ? 1 : 0)
        .onAppear {
            guard !revealed else { return }
            withAnimation(.smooth(duration: 1).delay(0.15)) { revealed = true }
        }
        .task(id: macs.map { $0.accounts.updated }) {
            await withTaskGroup(of: Void.self) { group in
                for mac in macs { group.addTask { await mac.tools.loadOutlook() } }
            }
        }
        .navigationTitle("Accounts")
        .toolbar {
            if root.macs.count > 1 {
                ToolbarItem(placement: .topBarLeading) { MacsMenu(namesState: false) }
            }
            ToolbarItem(placement: .topBarTrailing) { SheetButton(sheet: .settings) }
        }
        .refreshable {
            let failed = await withTaskGroup(of: Bool.self) { group in
                for mac in macs where !mac.mac.isOffline {
                    group.addTask {
                        do { try await mac.link?.engine.refreshAccounts() } catch { return true }
                        return false
                    }
                    group.addTask {
                        await mac.tools.loadOutlook()
                        return false
                    }
                }
                var failed = false
                for await result in group where result { failed = true }
                return failed
            }
            if failed { Pill.show("Couldn't refresh accounts") }
        }
        .overlay {
            if macs.allSatisfy({ $0.accounts.accounts.isEmpty }) {
                switch Self.emptyState(macs.map(\.mac.shown)) {
                case .noAccounts: ContentUnavailableView("No Accounts", systemImage: "person.crop.circle")
                case .pairAgain(let reason):
                    PairAgainView(reason: reason, mac: root.current.mac.name).background(Color(.systemGroupedBackground))
                case .waiting: ProgressView()
                case .capsule: EmptyView()
                }
            }
        }
    }

    enum Empty: Equatable {
        /// `capsule`: the connection capsule over the empty list says why it's empty.
        case noAccounts, waiting, capsule
        case pairAgain(MacConnection.Offline)
    }

    static func emptyState(_ states: [MacConnection.State]) -> Empty {
        if states.allSatisfy({ $0 == .live }) { return .noAccounts }
        if states.count == 1, case .offline(let reason) = states[0], reason.needsPairing { return .pairAgain(reason) }
        if states.contains(where: \.isOffline) { return .capsule }
        return .waiting
    }

    /// "Updated 2m ago" while every computer is reachable; nothing while one isn't, since its capsule says when it was last
    /// seen.
    static func freshness(_ macs: [AppModel], now: Date) -> String? {
        if macs.contains(where: \.mac.showsCached) { return nil }
        guard let updated = macs.compactMap(\.accounts.updated).max() else { return nil }
        return Formatting.age(of: updated, now: now) ?? "Updated just now"
    }
}

extension MacConnection {
    /// Out of reach for longer than a blip, so what the phone shows is what the computer last sent.
    var showsCached: Bool {
        switch shown {
        case .reconnecting, .offline: true
        case .connecting, .live: false
        }
    }
}

private struct MacAccounts: View {
    @State private var using: Set<String> = []
    let now: Date
    let header: Bool
    @Environment(AppModel.self) private var model
    /// As the list's rows fade (`ListFade`), so the capsule comes when it would on Sessions.
    @State private var faded = false

    var body: some View {
        content
            .environment(\.rowsFaded, faded)
            .modifier(FadeFollower(state: model.mac.shown, faded: $faded))
    }

    @ViewBuilder private var content: some View {
        let fableMode = model.tools.autopilot?.fableMode == true
        let cached = model.mac.showsCached
        let boards = ProviderBoard.boards(model.accounts.accounts, rooms: model.tools.outlook?.rooms ?? [], fableMode: fableMode, now: now)
        if header {
            Section {} header: {
                HStack(spacing: 6) {
                    ConnectionDot(state: model.mac.shown, tried: ConnectionTries.shared.at[model.macID])
                    Text(model.mac.name)
                }
                .foregroundStyle(.primary)
            }
            .headerProminence(.increased)
        }
        if ConnectionNotice.shown(for: model, faded: faded) != nil {
            Section { ConnectionCapsule().capsuleRow(grouped: true) }
        }
        // With one account per provider there is nowhere to move, so the card only shows what is waiting, if anything.
        // Past the fade, like Sessions, what the Mac said last dims (`faded`) and what needs it now is off (`needsLiveMac`).
        if !model.accounts.accounts.isEmpty {
            AutopilotCard(now: now, canMove: boards.contains { $0.provider.supportsLegacyActions && $0.hero != nil && !$0.others.isEmpty }).faded(faded)
        }
        ForEach(boards) { board in
            Section {
                if let hero = board.hero {
                    link(hero.account) {
                        if hero.read { LimitHero(gauge: hero, now: now, cached: cached) } else { UnreadHero(gauge: hero, now: now) }
                    }
                    .faded(faded)
                }
                ForEach(board.others) { gauge in
                    link(gauge.account) { AccountRingRow(gauge: gauge, now: now, cached: cached) }
                        .faded(faded)
                        .swipeActions(edge: .leading, allowsFullSwipe: true) { if usable(gauge.account) { useButton(gauge.account).tint(.accentColor) } }
                        .contextMenu { if usable(gauge.account) { useButton(gauge.account) } }
                }
                if let room = board.room { PoolRow(pool: ProviderBoard.pool(room, now: now)).faded(faded) }
            } header: {
                Label {
                    Text(board.provider.title)
                } icon: {
                    AgentMark(board.provider).accessibilityHidden(true)
                }
            }
        }
    }

    private func usable(_ account: RemoteAccount) -> Bool { account.provider.supportsLegacyActions && model.tools.can(.accountsUse) && !account.active && account.ready }

    private func useButton(_ account: RemoteAccount) -> some View {
        Button(using.contains(account.id) ? "Switching…" : "Use", systemImage: "arrow.left.arrow.right") { use(account) }
            .disabled(!using.isEmpty).needsLiveMac()
    }

    private func use(_ account: RemoteAccount) {
        guard using.isEmpty else { return }
        using.insert(account.id)
        let model = model
        Task {
            defer { using.remove(account.id) }
            do {
                try await model.use(account)
            } catch ToolError.cancelled {} catch {
                Pill.show(MacTools.message(error))
            }
        }
    }

    private func link(_ account: RemoteAccount, @ViewBuilder label: () -> some View) -> some View {
        NavigationLink(value: Route.account(account.id, mac: model.macID), label: label)
            .zoomSource("account-\(model.macID)-\(account.id)")
    }
}

extension UsageWindow {
    var shortLabel: String {
        switch id {
        case "five_hour": "5h"
        case "seven_day": "wk"
        default: label.replacingOccurrences(of: "Weekly ", with: "")
        }
    }

    var resetDate: Date? { resetsAt.map(Date.init(timeIntervalSince1970:)) }
}

extension RemoteAccount {
    static let limitedAt = 97.0

    func binding(at now: Date) -> UsageWindow? {
        let windows = limited == nil ? usage?.windows : usage?.windows.filter { !$0.id.hasPrefix("model:") }
        return windows?.max { $0.used(at: now.timeIntervalSince1970) < $1.used(at: now.timeIntervalSince1970) }
    }

    func used(at now: Date) -> Double { binding(at: now)?.used(at: now.timeIntervalSince1970) ?? 0 }
    func limited(at now: Date) -> Bool {
        guard let limited else { return used(at: now) >= Self.limitedAt }
        return limited && (backAt ?? .infinity) > now.timeIntervalSince1970
    }

    func fableOut(at now: Date) -> Bool { fableOut == true && (backAt ?? .infinity) > now.timeIntervalSince1970 }

    func needsAttention(at now: Date, fableMode: Bool = false) -> Bool {
        used(at: now) >= 90 || limited(at: now) || (fableMode && fableOut(at: now)) || (issue != nil && issue?.kind != .offline)
    }

    func staleSince(now: Date = .now) -> Date? {
        guard let readAt else { return nil }
        let date = Date(timeIntervalSince1970: readAt)
        return (usage?.stale == true || now.timeIntervalSince(date) > 15 * 60) ? date : nil
    }
}

struct AccountDetailView: View {
    @Environment(AppModel.self) private var model
    let accountID: String
    @State private var switching = false
    @State private var failure: String?
    @State private var switched = 0

    var body: some View {
        if let account = model.accounts.accounts.first(where: { $0.id == accountID }) {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                List {
                    if let issue = account.issue.flatMap({ RotationText.issue($0, now: context.date) }) {
                        Section {
                            Label {
                                Text(issue.text).foregroundStyle(issue.alarm ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                            } icon: {
                                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(issue.alarm ? .red : .orange)
                            }
                        } footer: {
                            if [.signedOut, .signIn, .replaced, .signInEnds].contains(account.issue?.kind) {
                                Text("Sign in on \(model.mac.name).")
                            }
                        }
                    }
                    let gauge = AccountGauge(account, now: context.date, fableMode: model.tools.autopilot?.fableMode == true)
                    Section {
                        if gauge.read {
                            LimitHero(gauge: gauge, now: context.date, cached: model.mac.showsCached, style: .detail)
                        } else {
                            UnreadHero(gauge: gauge, now: context.date)
                        }
                    }
                    if gauge.read {
                        Section {
                            ForEach(gauge.ordered) { reading in LimitDetailRow(gauge: gauge, reading: reading, now: context.date) }
                        }
                    }
                    if let extra = account.usage?.extra, extra.enabled {
                        Section { LabeledContent("Extra usage", value: extra.summary) }
                    }
                    useSection(account)
                    RotationControls(account: account)
                    let sessions = model.sessions.sessions.filter { $0.accountID.map { $0 == account.id } ?? ($0.accountName == account.name) }
                    if !sessions.isEmpty {
                        Section("Sessions") {
                            ForEach(sessions) { session in
                                NavigationLink(value: Route.session(session.id, mac: model.macID)) { SessionRow(session: session) }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .sensoryFeedback(.success, trigger: switched)
            .alert("Couldn't Switch", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
            .navigationTitle(account.name)
            .navigationSubtitle(account.email)
            .refreshable {
                do { try await model.link?.engine.refreshAccounts() } catch { Pill.show("Couldn't refresh accounts") }
            }
            .sessionActions()
            .zoomDestination("account-\(model.macID)-\(account.id)")
        }
    }
}

extension AccountDetailView {
    @ViewBuilder private func useSection(_ account: RemoteAccount) -> some View {
        // The one in use says so in its badge above.
        if account.provider.supportsLegacyActions, model.tools.can(.accountsUse), !account.active {
            Section {
                Button {
                    use(account)
                } label: {
                    HStack {
                        Text("Use This Account")
                        Spacer()
                        if switching { ProgressView() }
                    }
                }
                .disabled(switching || !account.ready)
            } footer: {
                if !account.ready {
                    Text("Sign in to \(account.name) on \(model.mac.name) first.")
                }
            }
        }
    }

    private func use(_ account: RemoteAccount) {
        switching = true
        Task {
            defer { switching = false }
            do {
                try await model.use(account)
                switched += 1
            } catch ToolError.cancelled {
            } catch {
                failure = MacTools.message(error)
            }
        }
    }
}

extension AppModel {
    /// Asks for Face ID; the demo has no host to ask and switches its sample accounts itself.
    func use(_ account: RemoteAccount) async throws {
        guard isDemo else { return try await tools.useAccount(account) }
        accounts.replace(accounts.accounts.map { $0.provider == account.provider ? $0.with(active: $0.id == account.id) : $0 })
    }
}

extension RemoteAccount {
    func with(active: Bool) -> RemoteAccount {
        copy(active: active)
    }

    func copy(active: Bool? = nil, priority: PriorityLevel? = nil, allowAuto: Bool? = nil) -> RemoteAccount {
        RemoteAccount(id: id, name: name, email: email, provider: provider, ready: ready, active: active ?? self.active, usage: usage, readAt: readAt,
                      sessions: sessions, priority: priority ?? self.priority, allowAuto: allowAuto ?? self.allowAuto, limited: limited,
                      fableOut: fableOut, backAt: backAt, issue: issue)
    }
}

/// For what the Mac does at once or not at all, unlike an answer, which waits in the outbox: off offline, and off once a
/// reconnect has lasted long enough for the list to fade.
struct NeedsLiveMac: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.rowsFaded) private var faded

    func body(content: Content) -> some View {
        content
            .needsMac()
            .disabled(faded && model.mac.shown != .live)
    }
}

extension View {
    func needsLiveMac() -> some View { modifier(NeedsLiveMac()) }
}
