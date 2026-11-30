import SideAProtocol
import SideARemoteShared
import SwiftUI

/// What Autopilot did, newest first, one section a day, each event a stop on a rail and the sessions it moved under it.
struct AutopilotTimeline: View {
    let state: AutopilotState
    let now: Date
    @Environment(AppModel.self) private var model

    struct Day: Identifiable, Equatable {
        let start: Date
        let title: String
        let events: [AutopilotDecision]
        var id: Date { start }
    }

    /// Newest first, held moves ahead of a log row from the same moment, without the waits those holds already stand for,
    /// grouped by the day they happened. The Mac sends holds oldest first, dated from when they began, and the log newest
    /// first, so the two are merged by time rather than joined.
    static func days(_ state: AutopilotState, now: Date, calendar: Calendar = .current) -> [Day] {
        let held = state.held ?? []
        let log = state.decisions.filter { row in !(row.kind == .waiting && held.contains { $0.from == row.from && $0.to == row.to }) }
        let events = (held + log).enumerated().sorted { ($0.element.at, -$0.offset) > ($1.element.at, -$1.offset) }.map(\.element)
        var days: [Day] = []
        for event in events {
            let start = calendar.startOfDay(for: Date(timeIntervalSince1970: event.at))
            if let last = days.last, last.start == start {
                days[days.count - 1] = Day(start: start, title: last.title, events: last.events + [event])
            } else {
                days.append(Day(start: start, title: dayTitle(start, now: now, calendar: calendar), events: [event]))
            }
        }
        return days
    }

    static func dayTitle(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    }

    var body: some View {
        let days = Self.days(state, now: now)
        if days.isEmpty {
            Section("History") {
                Text(state.enabled ? "No moves yet." : "Off.").foregroundStyle(.secondary)
            }
        } else {
            ForEach(days) { day in
                Section(day.title) {
                    // One row a day, so the rail is a single drawing: List leaves seams between rows that break it.
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(day.events.enumerated()), id: \.element.id) { index, event in
                            TimelineEntry(decision: event, first: index == 0, last: index == day.events.count - 1)
                        }
                    }
                    .padding(.vertical, Space.xxs)
                }
            }
        }
    }
}

private struct TimelineEntry: View {
    let decision: AutopilotDecision
    let first: Bool
    let last: Bool
    @Environment(AppModel.self) private var model
    @ScaledMetric(relativeTo: .subheadline) private var icon: CGFloat = 28

    var body: some View {
        HStack(alignment: .top, spacing: Space.s) {
            Image(systemName: symbol)
                .font(.system(size: icon * 0.43, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: icon, height: icon)
                .background {
                    Circle().fill(Color(.secondarySystemGroupedBackground))
                    Circle().fill(tint.opacity(0.16))
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                        Text(decision.title).font(.subheadline.weight(.semibold))
                        Spacer(minLength: Space.xs)
                        Text(Date(timeIntervalSince1970: decision.at).formatted(date: .omitted, time: .shortened))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if !decision.reason.isEmpty {
                        Text(AutopilotSummary.reason(decision.reason)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.top, (icon - 20) / 2)
                .accessibilityElement(children: .combine)
                ForEach(decision.sessions, id: \.sessionID) { moved in
                    NavigationLink(value: Route.session(moved.sessionID, mac: model.macID)) {
                        HStack(spacing: Space.xs) {
                            Image(systemName: "arrow.turn.down.right").font(.footnote).foregroundStyle(.tertiary).accessibilityHidden(true)
                            Text(moved.title).font(.subheadline).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.leading)
                            Spacer(minLength: Space.xs)
                        }
                        .frame(minHeight: 36)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, Space.s)
        .background(alignment: .topLeading) {
            GeometryReader { proxy in
                Path { path in
                    let x = icon / 2
                    let top = Space.s
                    if !first { path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: top)) }
                    if !last { path.move(to: CGPoint(x: x, y: top + icon)); path.addLine(to: CGPoint(x: x, y: proxy.size.height)) }
                }
                .stroke(Color(.quaternaryLabel), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
            .accessibilityHidden(true)
        }
    }

    /// The same symbol as the card's line for the same thing: a pause for a move held until sessions pause, the
    /// triangle for nowhere to move. The hourglass is only for sessions waiting on a limit, which the log doesn't list.
    private var symbol: String {
        switch decision.kind {
        case .moved: "arrow.left.arrow.right"
        case .waiting: "pause.fill"
        case .failed: "xmark"
        case .answered: "checkmark.bubble.fill"
        case .continued: "play.fill"
        case .stuck: "exclamationmark.triangle.fill"
        case .priorityWait: "clock"
        default: "sparkles"
        }
    }

    private var tint: Color {
        switch decision.kind {
        case .failed, .stuck: .red
        case .waiting, .priorityWait: .amber
        default: .accentColor
        }
    }
}
