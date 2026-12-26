import SideACore
import SideAProtocol
import SwiftUI

/// Calm, monochrome 4-column Quiet Dual fleet overview (`Needs You` / `Working` / `Ready` / `Idle`) aligned with
/// Side A iOS card anatomy. Clicking any card jumps straight into its conversation in Sessions view.
struct SessionsBoardView: View {
    @Bindable var model: SessionStore

    var body: some View {
        let listed = model.sidebar.listed
        let needsYou = listed.waiting
        let working = listed.working
        let ready = listed.finished
        let liveIdle = listed.idle

        HStack(spacing: 0) {
            boardColumn(title: "Needs You", symbol: "exclamationmark.circle.fill", tint: Ink.amber, count: needsYou.count) {
                ForEach(needsYou) { session in
                    BoardLiveCard(model: model, session: session, needsYou: true)
                }
            }
            Divider()
            boardColumn(title: "Working", symbol: "circle.dotted", tint: Color.accentColor, count: working.count) {
                ForEach(working) { session in
                    BoardLiveCard(model: model, session: session, needsYou: false)
                }
            }
            Divider()
            boardColumn(title: "Ready", symbol: "checkmark.circle", tint: .secondary, count: ready.count) {
                ForEach(ready) { item in
                    BoardFinishedCard(model: model, item: item)
                }
            }
            Divider()
            boardColumn(title: "Idle", symbol: "checkmark.circle", tint: Color.secondary.opacity(0.6), count: liveIdle.count) {
                ForEach(liveIdle) { session in
                    BoardLiveCard(model: model, session: session, needsYou: false)
                }
            }
        }
        .background(.background)
    }

    @ViewBuilder
    private func boardColumn<Content: View>(
        title: String,
        symbol: String,
        tint: Color,
        count: Int,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            if count == 0 {
                VStack {
                    Spacer(minLength: 40)
                    Text("Nothing here")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        content()
                    }
                    .padding(12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct BoardLiveCard: View {
    @Bindable var model: SessionStore
    let session: LiveSession
    let needsYou: Bool
    @Environment(\.controlActiveState) private var window
    @State private var hovered = false

    var body: some View {
        let key = WireBuilders.key(session)
        let title = session.sessionID.flatMap { model.names[$0] } ?? session.title ?? session.name ?? model.project(of: session.cwd)
        let project = model.project(of: session.cwd)
        let accountID = model.accountID(of: session)
        let accountName = accountID.flatMap { id in model.store.config.accounts.first { $0.id == id }?.name }
        let pull = model.store.remote.pulls.pull(session.prUrl)
        let replyAt = session.since.map { $0 > 1e11 ? $0 / 1000 : $0 }
        let cache = PromptCache.info(
            agent: session.provider,
            status: session.status.wire,
            lastReplyAt: replyAt,
            poolMode: model.store.pool != nil && accountID != nil,
            subscriber: accountID != nil
        )
        let meta = model.store.remote.upgrades.sessionMeta.entry(for: key)
        let pending = model.store.island.pending.first {
            ($0.request.sessionID != nil && $0.request.sessionID == session.sessionID) || $0.request.pid == session.pid
        }
        let selected = session.sessionID != nil && model.selectedID == session.sessionID
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        VStack(alignment: .leading, spacing: 6) {
            Button(action: openCard) {
                VStack(alignment: .leading, spacing: 6) {
                    cardHeader(title: title, muted: meta?.muted == true)
                    if let fact = boardFact(checkpoint: meta?.checkpoint, pending: pending) {
                        Text(fact)
                            .font(.system(size: 12))
                            .foregroundStyle(needsYou ? Ink.amberText : session.flag != nil ? Color.red : .secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    cardFooter(project: project, accountName: accountName, cache: cache, pull: pull)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(needsYou ? "needs you" : session.status.rawValue), \(project)")
            if let pending {
                approvalRow(pending)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(hovered ? Color.primary.opacity(0.04) : Color(nsColor: .controlBackgroundColor).opacity(0.55)))
        .overlay(shape.strokeBorder(selected ? Color.accentColor : Ink.line, lineWidth: selected ? 1.5 : 1))
        .onHover { hovered = $0 }
    }

    private func openCard() {
        if let id = session.sessionID {
            model.open(id)
            withAnimation(Ink.glide) { model.desk.viewMode = .sessions }
        } else {
            model.show(session)
        }
    }

    private func cardHeader(title: String, muted: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            TitleMark(session.provider)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if muted {
                Image(systemName: "bell.slash")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .help("Notifications muted")
            }
            if let since = session.since {
                let secs = max(0, Date().timeIntervalSince1970 - (since > 1e11 ? since / 1000 : since))
                Text(boardShortAge(secs))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func cardFooter(project: String, accountName: String?, cache: PromptCacheInfo?, pull: PullRequest?) -> some View {
        HStack(spacing: 6) {
            Text(project)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            if let accountName {
                Text("· \(accountName)")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let cache {
                BoardCacheLabel(cache: cache)
            }
            if let pull, let number = pull.number {
                BoardPRLabel(number: number, checks: pull.checks)
            }
            if let tasks = session.backgroundTasks, !tasks.isEmpty {
                let active = tasks.filter { ["running", "working", "in_progress", "busy", "pending"].contains(($0.status ?? "").lowercased()) }.count
                Label("\(active > 0 ? active : tasks.count)", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func approvalRow(_ pending: Island.Pending) -> some View {
        let needsFullReview = pending.request.risk == .destructive || Self.requiresReview(pending.request.action)
        return HStack(spacing: 6) {
            if needsFullReview {
                Button(action: openCard) { Text("Review…").foregroundStyle(onTint(pending.request.risk == .destructive ? .white : .black)) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(pending.request.risk == .destructive ? .red : Ink.amberFill)
            } else {
                Button("Deny") {
                    model.store.island.answer(.deny(nil), pending.id, confirmed: false)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)

                Button { model.store.island.answer(.allow, pending.id, confirmed: false) } label: { Text("Allow").foregroundStyle(onTint(.black)) }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(Ink.amberFill)
            }
            Spacer()
        }
        .padding(.top, 2)
    }

    /// macOS takes the tint out of a button while the window is behind another app, so a label made for the tint goes too.
    private func onTint(_ label: Color) -> Color { window == .inactive ? .primary : label }

    private static func requiresReview(_ action: IslandAction) -> Bool {
        switch action {
        case .question, .plan: true
        default: false
        }
    }

    private func boardFact(checkpoint: String?, pending: Island.Pending?) -> String? {
        if let pending { return pending.request.reason ?? pending.request.riskReason ?? pending.request.tool }
        if let flag = session.flag { return flag.text }
        if let checkpoint, !checkpoint.isEmpty { return checkpoint }
        if let waiting = session.waitingFor, !waiting.isEmpty { return waiting }
        if let step = session.activity, !step.isEmpty { return step }
        return nil
    }
}

private struct BoardFinishedCard: View {
    @Bindable var model: SessionStore
    let item: Island.Ready
    @State private var hovered = false

    var body: some View {
        let selected = item.finish.sessionID != nil && model.selectedID == item.finish.sessionID
        let live = item.finish.sessionID.flatMap { model.liveByID[$0] }
        let pull = live.flatMap { model.store.remote.pulls.pull($0.prUrl) }
        let accountID = live.flatMap { model.accountID(of: $0) }
        let cache = live.flatMap { session in
            PromptCache.info(
                agent: session.provider,
                status: .finished,
                lastReplyAt: item.at.timeIntervalSince1970,
                poolMode: model.store.pool != nil && accountID != nil,
                subscriber: accountID != nil
            )
        }
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        Button {
            if let id = item.finish.sessionID {
                model.open(id)
                withAnimation(Ink.glide) { model.desk.viewMode = .sessions }
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    TitleMark(live?.provider ?? .claude)
                    Text(item.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text(boardShortAge(max(0, Date().timeIntervalSince(item.at))))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if !item.finish.summary.isEmpty {
                    Text(item.finish.summary)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                HStack(spacing: 6) {
                    if let cwd = item.finish.cwd {
                        Text(model.project(of: cwd))
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let cache {
                        BoardCacheLabel(cache: cache)
                    }
                    if let pull, let number = pull.number {
                        BoardPRLabel(number: number, checks: pull.checks)
                    }
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(hovered ? Color.primary.opacity(0.04) : Color(nsColor: .controlBackgroundColor).opacity(0.55)))
            .overlay(shape.strokeBorder(selected ? Color.accentColor : Ink.line, lineWidth: selected ? 1.5 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title), ready")
        .onHover { hovered = $0 }
    }
}

struct BoardCacheLabel: View {
    let cache: PromptCacheInfo

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let warmth = PromptCache.warmth(of: cache, now: context.date.timeIntervalSince1970)
            switch warmth {
            case .warm(let secs):
                Label(PromptCache.countdownText(remainingSeconds: secs), systemImage: "timer")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            case .expiringSoon(let secs):
                Label(PromptCache.countdownText(remainingSeconds: secs), systemImage: "timer")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Ink.amberText)
            case .cold:
                EmptyView()
            }
        }
    }
}

struct BoardPRLabel: View {
    let number: Int
    let checks: PullRequest.Checks?

    var body: some View {
        let color: Color = switch checks {
        case .failing: .red
        case .passing: Ink.ready
        case .pending: Ink.amber
        default: .secondary
        }
        let state = switch checks {
        case .failing: "Checks failing"
        case .passing: "Checks passed"
        case .pending: "Checks running"
        default: ""
        }
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text("#\(number)").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary)
        }
        .help(state)
        .accessibilityElement()
        .accessibilityLabel("Pull request \(number)")
        .accessibilityValue(state)
    }
}

private func boardShortAge(_ seconds: TimeInterval) -> String {
    if seconds < 60 { return "now" }
    if seconds < 3600 { return "\(Int(seconds / 60))m" }
    if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
    return "\(Int(seconds / 86_400))d"
}

/// Calm Quiet Dual titlebar strip: `Sessions | Board` segmented switcher (with Needs You count),
/// Worktrees/Clean Up button, and Changes Inspector toggle.
struct QuietDualTopBar: View {
    @Bindable var model: SessionStore

    var body: some View {
        let listed = model.sidebar.listed
        let needsCount = listed.waiting.count
        let liveCount = model.live.count
        let workingCount = listed.working.count

        HStack(spacing: 10) {
            if model.desk.viewMode == .sessions {
                Button {
                    withAnimation(Ink.glide) { model.desk.sidebarHidden.toggle() }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 12.5))
                        .foregroundStyle(model.desk.sidebarHidden ? .tertiary : .secondary)
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.plain)
                .modifier(HoverPlate())
                .help(model.desk.sidebarHidden ? "Show Sidebar (⌘0)" : "Hide Sidebar (⌘0)")
                .accessibilityLabel(model.desk.sidebarHidden ? "Show sidebar" : "Hide sidebar")
            }

            Spacer()

            HStack(spacing: 2) {
                ForEach(SessionsViewMode.allCases, id: \.self) { mode in
                    let active = model.desk.viewMode == mode
                    Button {
                        withAnimation(Ink.glide) { model.desk.viewMode = mode }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: mode == .sessions ? "list.bullet" : "square.grid.2x2")
                                .font(.system(size: 11, weight: .medium))
                            Text(mode.title)
                                .font(.system(size: 12, weight: active ? .semibold : .regular))
                            if mode == .board, needsCount > 0 {
                                Text("\(needsCount)")
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Ink.amberFill, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .foregroundStyle(active ? .primary : .secondary)
                        .background(active ? Color(nsColor: .controlBackgroundColor) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: active ? .black.opacity(0.08) : .clear, radius: 1, y: 0.5)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .help("Switch between Sessions and Board view (⌘B)")

            Spacer()

            HStack(spacing: 6) {
                if liveCount > 0 {
                    Text(workingCount > 0 ? "\(liveCount) live · \(workingCount) working" : "\(liveCount) live")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Button {
                    model.desk.cleanupOpen = true
                } label: {
                    Image(systemName: "folder.badge.minus")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.plain)
                .modifier(HoverPlate())
                .help("Clean Up Worktrees & Sessions…")
                .accessibilityLabel("Clean up worktrees and sessions")

                if model.desk.viewMode == .sessions, model.openLive != nil {
                    Button {
                        withAnimation(Ink.glide) { model.desk.changesInspectorOpen.toggle() }
                    } label: {
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 12.5))
                            .foregroundStyle(model.desk.changesInspectorOpen ? Color.accentColor : .secondary)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.plain)
                    .modifier(HoverPlate())
                    .help(model.desk.changesInspectorOpen ? "Hide Changes Inspector (⌥⌘0)" : "Show Changes Inspector (⌥⌘0)")
                    .accessibilityLabel("Toggle changes inspector")
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(.background.secondary.opacity(0.6))
    }
}

/// Collapsible indented child rows beneath a parent session in the Mac sidebar (#7 Lineage Tree).
struct LineageChildrenBlock: View {
    let model: SessionStore
    let parentKey: String
    let children: [LiveSession]
    @Binding var expanded: Set<String>

    var body: some View {
        let working = children.filter(\.status.isWorking).count
        let waiting = children.filter(\.status.isWaiting).count
        let isOpen = expanded.contains(parentKey) || waiting > 0
        let summary = SessionLineage.summary(working: working, waiting: waiting, total: children.count)

        VStack(alignment: .leading, spacing: 1) {
            Button {
                withAnimation(Ink.glide) { expanded.formSymmetricDifference([parentKey]) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 9.5))
                        .foregroundStyle(waiting > 0 ? Ink.amber : .secondary)
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundStyle(waiting > 0 ? Ink.amberText : .secondary)
                    Spacer()
                }
                .padding(.leading, 22)
                .padding(.trailing, 8)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                ForEach(children) { child in
                    RunningRow(model: model, session: child)
                        .padding(.leading, 16)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(Ink.line)
                                .frame(width: 1)
                                .padding(.leading, 10)
                        }
                        .modifier(NumberHint(model: model, id: child.sessionID))
                }
            }
        }
    }
}
