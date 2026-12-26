import SideAProtocol
import SwiftUI

/// Whisper-quiet prompt-cache countdown pill (`3:42`, amber under 60 s, hidden once expired) so users can reply
/// before uncached conversation tokens resend.
struct CacheTimerBadge: View {
    let cache: PromptCacheInfo
    var compact = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = Int(ceil(cache.expiresAt - context.date.timeIntervalSince1970))
            if remaining > 0 {
                let warning = remaining <= 60
                let label = String(format: "%d:%02d", remaining / 60, remaining % 60)
                HStack(spacing: 3) {
                    Image(systemName: "timer")
                        .imageScale(.small)
                    Text(label)
                        .monospacedDigit()
                }
                .font(compact ? .caption2.monospacedDigit() : .footnote.monospacedDigit())
                .foregroundStyle(warning ? Color.amberText : Color.secondary)
                .lineLimit(1)
                .fixedSize()
                .accessibilityLabel("Prompt cache expires in \(remaining / 60) minutes \(remaining % 60) seconds")
            }
        }
    }
}

/// Compact subagent/child count indicator shown on session rows when background subagents are active.
struct SubagentsBadge: View {
    let subagents: [SubagentSummary]

    var body: some View {
        let active = subagents.filter { $0.status == .working }.count
        let failed = subagents.contains(where: \.failed)
        if !subagents.isEmpty {
            HStack(spacing: 3) {
                Image(systemName: failed ? "exclamationmark.triangle.fill" : "point.3.connected.trianglepath.dotted")
                    .imageScale(.small)
                    .foregroundStyle(failed ? Color.destructive : active > 0 ? Color.accentColor : Color.secondary)
                Text(active > 0 ? "\(active)/\(subagents.count)" : "\(subagents.count)")
                    .monospacedDigit()
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
            .accessibilityLabel("\(subagents.count) subagents, \(active) running")
        }
    }
}

/// Collapsible child-worker disclosure row beneath a parent session in iOS `SessionsView` (#7 Lineage Tree).
struct LineageDisclosureRow: View {
    let children: [RemoteSession]
    var under: GroupBy = .none
    @Environment(AppModel.self) private var model
    @State private var expanded = false

    var body: some View {
        let working = children.filter { $0.status == .working || $0.status == .starting }.count
        let waiting = children.filter { $0.status == .waiting || !$0.openRequests.isEmpty }.count
        let summary = SessionLineage.summary(working: working, waiting: waiting, total: children.count)

        DisclosureGroup(isExpanded: waiting > 0 ? .constant(true) : $expanded) {
            ForEach(children) { child in
                SessionLink(session: child, under: under, hold: model.sessions.held[child.id])
                    .padding(.leading, Space.m)
            }
        } label: {
            Label(summary, systemImage: "point.3.connected.trianglepath.dotted")
                .font(.footnote)
                .foregroundStyle(waiting > 0 ? Color.amberText : .secondary)
        }
    }
}
