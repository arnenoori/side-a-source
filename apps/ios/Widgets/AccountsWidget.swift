import SideARemoteShared
import SwiftUI
import WidgetKit

struct AccountsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Accounts", provider: SnapshotProvider()) { entry in
            AccountsWidgetView(entry: entry)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .containerBackground(.background, for: .widget)
                .widgetURL(URL(string: "sidea-remote://accounts"))
        }
        .configurationDisplayName("Accounts")
        .description("Each account's 5-hour and weekly limits.")
        .supportedFamilies([.systemMedium])
    }
}

struct AccountsWidgetView: View {
    let entry: SnapshotEntry

    var body: some View {
        if let snapshot = entry.snapshot {
            if snapshot.accounts.isEmpty {
                Text("No accounts yet").font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 8) {
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(snapshot.accounts) { account in
                            column(account).frame(maxWidth: .infinity)
                        }
                    }
                    if let asOf = entry.asOf {
                        Text(asOf).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .frame(maxHeight: .infinity)
            }
        } else {
            PairFirst(centred: true)
        }
    }

    private func column(_ account: WidgetSnapshot.Account) -> some View {
        // The same rings as the Accounts tab: the week outside, the 5 hours inside, each as full as what is left.
        let rings = [LimitRings.Ring(id: "seven_day", used: account.weekly), LimitRings.Ring(id: "five_hour", used: account.fiveHour)]
        let tightest = rings.compactMap { ring in ring.left.map { (left: Int($0), level: ring.level) } }.min { $0.left < $1.left }
        let palette = LimitRings.Palette(accent: Accent.current)
        return VStack(spacing: 6) {
            LimitRings(rings, palette: palette)
                .frame(width: 58, height: 58)
            VStack(spacing: 0) {
                Text(account.name)
                    .font(.caption.weight(account.active ? .semibold : .regular))
                    .lineLimit(1)
                Text(tightest.map { $0.level == .out ? "Out" : Remaining.text($0.left) } ?? "–")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(tightest.map { $0.level == .normal ? AnyShapeStyle(.secondary) : AnyShapeStyle(palette.text($0.level)) }
                                     ?? AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(account.name)" + (account.active ? ", in use" : "")
                            + (account.weekly.map { ", week \(Remaining.left(used: $0)) percent left" } ?? "")
                            + (account.fiveHour.map { ", 5 hours \(Remaining.left(used: $0)) percent left" } ?? ""))
    }
}

#Preview("Accounts", as: .systemMedium) {
    AccountsWidget()
} timeline: {
    SnapshotEntry(date: .now, snapshot: .placeholder)
}
