import SideARemoteShared
import SwiftUI
import WidgetKit

struct LimitWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Limit", provider: SnapshotProvider()) { entry in
            LimitWidgetView(entry: entry)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
        .configurationDisplayName("Limit")
        .description("The tightest limit on the account in use.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryInline])
    }
}

struct LimitWidgetView: View {
    @Environment(\.widgetFamily) private var widgetFamily
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: SnapshotEntry
    var familyOverride: WidgetFamily?
    private var family: WidgetFamily { familyOverride ?? widgetFamily }

    var body: some View {
        content
            .widgetURL(URL(string: "sidea-remote://accounts"))
            .containerBackground(for: .widget) {
                if family == .systemSmall && renderingMode == .fullColor { LCDBackground() }
            }
    }

    @ViewBuilder private var content: some View {
        let limit = entry.snapshot?.tightest
        switch family {
        case .accessoryCircular:
            if let limit {
                // A capacity gauge reads as what remains, so it shows what is left, as the app does.
                let left = Remaining.left(used: limit.percent)
                Gauge(value: Double(left), in: 0...100) {
                    Text(limit.window)
                } currentValueLabel: {
                    Text("\(left)").monospacedDigit()
                        .contentTransition(.numericText(value: Double(left)))
                }
                .gaugeStyle(.accessoryCircularCapacity)
                // Amber near a limit and red when out, as the app draws it, where the lock screen shows colour.
                .tint(LimitRings.Palette(accent: Accent.current).color(LimitLevel(left: left)))
                .widgetAccentable()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(limit.account), \(limit.window), \(left) percent left")
            } else {
                Gauge(value: 0, in: 0...100) { Text("") } currentValueLabel: { Image(systemName: "minus") }
                    .gaugeStyle(.accessoryCircularCapacity)
            }
        case .accessoryInline:
            if let limit {
                let left = "\(limit.account) \(limit.window) \(Remaining.text(Remaining.left(used: limit.percent)))"
                // "left" makes the line longer than it was, so the reset goes first when the line is full.
                ViewThatFits {
                    if let resetsAt = limit.resetsAt { Text(left + " · \(Formatting.reset(resetsAt, now: entry.date))") }
                    Text(left)
                }
            } else {
                Text("Side A · no limits yet")
            }
        default:
            if entry.snapshot == nil {
                PairFirst()
            } else if let limit {
                plate(limit)
            } else {
                Text("No limits yet").font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func plate(_ limit: WidgetSnapshot.Limit) -> some View {
        let left = Remaining.left(used: limit.percent)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(limit.account).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(limit.window) left").lineLimit(1)
            }
            .font(.caption.monospaced().weight(.semibold))
            .textCase(.uppercase)
            .opacity(0.75)
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text("\(left)")
                    .font(.system(size: 50, weight: .semibold, design: .monospaced))
                    .contentTransition(.numericText(value: Double(left)))
                    .widgetAccentable()
                Text("%").font(.system(size: 22, weight: .semibold, design: .monospaced)).opacity(0.75)
            }
            .minimumScaleFactor(0.6)
            .lineLimit(1)
            Spacer(minLength: 0)
            Group {
                if let asOf = entry.asOf {
                    Text(asOf)
                } else if let reset = limit.resetsAt {
                    Text("resets \(Formatting.reset(reset, now: entry.date))")
                }
            }
            .font(.caption2.monospaced().weight(.medium))
            .textCase(.uppercase)
            .opacity(0.75)
        }
        .foregroundStyle(renderingMode == .fullColor ? Color("LCDInk") : .primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(limit.account), \(limit.window) limit, \(left) percent left"
                            + (limit.resetsAt.map { ", resets \($0.formatted(date: .omitted, time: .shortened))" } ?? ""))
    }
}

private struct LCDBackground: View {
    var body: some View {
        Color("LCDPlate")
            .overlay(alignment: .top) {
                LinearGradient(colors: [.black.opacity(0.12), .clear], startPoint: .top, endPoint: .center)
            }
    }
}

#Preview("Small", as: .systemSmall) {
    LimitWidget()
} timeline: {
    SnapshotEntry(date: .now, snapshot: .placeholder)
}

#Preview("Circular", as: .accessoryCircular) {
    LimitWidget()
} timeline: {
    SnapshotEntry(date: .now, snapshot: .placeholder)
}
