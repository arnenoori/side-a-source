import SideARemoteShared
import SwiftUI
import WidgetKit

struct SessionsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Sessions", provider: SnapshotProvider()) { entry in
            SessionsWidgetView(entry: entry)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Sessions")
        .description("What's working and what needs you.")
        .supportedFamilies([.systemMedium, .systemLarge, .accessoryRectangular])
    }
}

struct SessionsWidgetView: View {
    @Environment(\.widgetFamily) private var widgetFamily
    let entry: SnapshotEntry
    var familyOverride: WidgetFamily?
    private var family: WidgetFamily { familyOverride ?? widgetFamily }

    var body: some View {
        if let snapshot = entry.snapshot {
            switch family {
            case .accessoryRectangular: rectangular(snapshot)
            case _ where Self.isResting(snapshot): resting(snapshot)
            case .systemLarge: large(snapshot)
            default: medium(snapshot)
            }
        } else if family == .accessoryRectangular {
            PairFirst(compact: true)
        } else {
            PairFirst(centred: true)
        }
    }

    private func medium(_ snapshot: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            header(snapshot)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(snapshot.sessions.prefix(3)) { row($0, in: snapshot) }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func large(_ snapshot: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            header(snapshot)
            ForEach([WidgetSnapshot.Session.Phase.needsYou, .working], id: \.self) { phase in
                let rows = snapshot.sessions.filter { $0.phase == phase }
                if !rows.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        Group {
                            if phase == .needsYou {
                                Text("Needs you").foregroundStyle(NeedsYou.text).widgetAccentable()
                            } else {
                                Text("Working").foregroundStyle(.secondary)
                            }
                        }
                        .font(.caption.weight(.semibold))
                        ForEach(rows) { row($0, in: snapshot) }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func header(_ snapshot: WidgetSnapshot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if snapshot.waiting > 0 {
                Text("\(snapshot.waiting) needs you").foregroundStyle(NeedsYou.text).widgetAccentable()
                    .contentTransition(.numericText(value: Double(snapshot.waiting)))
                if snapshot.working > 0 { Text(" · ").foregroundStyle(.secondary) }
            }
            // A count of none is left out.
            if snapshot.working > 0 {
                Text("\(snapshot.working) working")
                    .contentTransition(.numericText(value: Double(snapshot.working)))
            }
            Spacer(minLength: 6)
            Text(entry.asOf ?? snapshot.macName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .font(.subheadline.weight(.semibold))
        .monospacedDigit()
    }

    private func row(_ session: WidgetSnapshot.Session, in snapshot: WidgetSnapshot) -> some View {
        Link(destination: snapshot.sessionURL(session.id) ?? URL(string: "sidea-remote://")!) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                glyph(session)
                VStack(alignment: .leading, spacing: 1) {
                    // A Link tints its label; titles stay in the label colour.
                    Text(session.title).font(.subheadline.weight(.medium)).foregroundStyle(Color(.label)).lineLimit(1)
                    if let line = session.line {
                        Text(line)
                            .font(session.phase == .working ? .caption.monospaced() : .caption)
                            .foregroundStyle(session.phase == .needsYou ? NeedsYou.text : Color(.secondaryLabel))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func glyph(_ session: WidgetSnapshot.Session) -> some View {
        Group {
            if session.phase == .needsYou {
                NeedsYouGlyph(ask: session.ask)
            } else {
                Image(systemName: "progress.indicator").foregroundStyle(Color(.secondaryLabel))
            }
        }
        .font(.subheadline)
        .frame(width: 18)
    }

    /// The app's mark for a session at rest, where nothing runs: not the working spinner.
    static let restingSymbol = "checkmark.circle"

    static func isResting(_ snapshot: WidgetSnapshot) -> Bool { snapshot.sessions.isEmpty && snapshot.waiting == 0 && snapshot.working == 0 }

    /// Nothing to list. A heading over an empty widget read as one that failed to load, so the medium and large sizes say
    /// it in their middle, with the Mac's name (or how old this is) where the header puts it.
    private func resting(_ snapshot: WidgetSnapshot) -> some View {
        VStack(spacing: 4) {
            Image(systemName: Self.restingSymbol).font(.title3).accessibilityHidden(true)
            Text("Nothing running").font(.subheadline)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) { header(snapshot) }
    }

    /// What the first session waiting asks for, as its row's disc.
    private func waitingSymbol(_ snapshot: WidgetSnapshot) -> String {
        (snapshot.sessions.first { $0.phase == .needsYou }?.ask ?? .attention).symbol + ".circle.fill"
    }

    /// Three lines, one thing each: how many and how they are, the session first in line, and what it asks or is doing,
    /// in the words its row uses.
    @ViewBuilder private func rectangular(_ snapshot: WidgetSnapshot) -> some View {
        let first = snapshot.sessions.first { $0.phase == .needsYou } ?? snapshot.sessions.first
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Image(systemName: snapshot.waiting > 0 ? waitingSymbol(snapshot) : snapshot.working > 0 ? "progress.indicator" : Self.restingSymbol)
                Group {
                    if snapshot.waiting > 0 {
                        Text("\(snapshot.waiting) needs you").contentTransition(.numericText(value: Double(snapshot.waiting)))
                    } else if snapshot.working > 0 {
                        Text("\(snapshot.working) working").contentTransition(.numericText(value: Double(snapshot.working)))
                    } else {
                        Text("Nothing running")
                    }
                }
                .lineLimit(1)
            }
            .contentTransition(.symbolEffect(.replace))
            .font(.headline)
            .widgetAccentable()
            if let first {
                Text(first.title).font(.caption.weight(.medium)).lineLimit(1)
                if let line = first.line {
                    Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(first.flatMap { snapshot.sessionURL($0.id) })
    }
}

#Preview("Medium", as: .systemMedium) {
    SessionsWidget()
} timeline: {
    SnapshotEntry(date: .now, snapshot: .placeholder)
}

#Preview("Large", as: .systemLarge) {
    SessionsWidget()
} timeline: {
    SnapshotEntry(date: .now, snapshot: .placeholder)
}
