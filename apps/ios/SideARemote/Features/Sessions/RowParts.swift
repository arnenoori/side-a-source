import SideAProtocol
import SwiftUI

/// The one clock the session list reads. A row's time reads `seconds` only in a session's first minute of work and
/// `tens` otherwise, so a tick invalidates just the labels it changes, never the list.
@Observable
final class ListClock {
    nonisolated deinit {}

    private(set) var seconds = Date.now
    private(set) var tens = Date.now

    /// Ticks on the second while the list is on screen; the caller's task ends it.
    func run() async {
        while !Task.isCancelled {
            let now = Date.now
            seconds = now
            if now.timeIntervalSince(tens) >= 10 { tens = now }
            try? await Task.sleep(for: .seconds(1 - now.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)))
        }
    }
}

/// A row's time. While its Mac isn't answering nothing counts by the second (a clock that kept going would say the
/// session did too), but the time is still read against now, on the ten-second tick.
struct RowTimeText: View {
    let glyph: RowGlyph
    let since: Date
    var live = true
    @Environment(ListClock.self) private var clock: ListClock?

    var body: some View {
        Text(RowTime.text(glyph, since: since, now: now, live: live))
            .contentTransition(.numericText(countsDown: false))
    }

    private var now: Date {
        guard let clock else { return .now }
        return live && RowTime.needsSeconds(glyph, since: since, now: clock.tens) ? clock.seconds : clock.tens
    }
}

/// A ring filled as far as the context is, amber near full, with the percentage beside it. When the Mac only counts
/// tokens the phone can't fill a ring (it doesn't know the model's window), so it says "192k tokens" with the warning
/// the Mac gives at that size.
struct ContextMeterView: View {
    let meter: RowContextMeter
    @ScaledMetric(relativeTo: .footnote) private var size: CGFloat = 12

    var body: some View {
        HStack(spacing: 4) {
            if let percent = meter.percent {
                ZStack {
                    Circle().stroke(Color(.quaternaryLabel), lineWidth: size * 0.22)
                    Circle()
                        .trim(from: 0, to: percent / 100)
                        .stroke(style: StrokeStyle(lineWidth: size * 0.22, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .foregroundStyle(meter.warns ? Color.amber : Color(.secondaryLabel))
                }
                .frame(width: size, height: size)
            } else {
                Image(systemName: "exclamationmark.triangle.fill").imageScale(.small)
            }
            Text(meter.text).monospacedDigit()
        }
        .font(.footnote)
        .foregroundStyle(meter.warns ? AnyShapeStyle(Color.amberText) : AnyShapeStyle(.secondary))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(meter.spoken)
    }
}

/// The line under a row's title, in the colour of what it is.
struct RowFactText: View {
    let fact: RowFact

    var body: some View {
        Group {
            if let symbol = fact.symbol {
                Text("\(Image(systemName: symbol)) \(fact.text)")
            } else {
                Text(fact.text)
            }
        }
        .font(fact.code ? .footnote.monospaced().weight(.medium) : .subheadline.weight(fact.tone == .needsYou ? .medium : .regular))
        .foregroundStyle(style)
        .lineLimit(fact.lines)
    }

    private var style: AnyShapeStyle {
        switch fact.tone {
        case .needsYou: AnyShapeStyle(Color.amberText)
        case .failure: AnyShapeStyle(Color.destructive)
        case .move: AnyShapeStyle(.tint)
        case .quiet: AnyShapeStyle(.secondary)
        }
    }
}

/// The header over a phase's rows: its name and how many there are.
struct PhaseHeader: View {
    let title: String
    let count: Int
    var tint = Color(.secondaryLabel)

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            // Hierarchical .secondary resolves against the header's own grey and fades; name the colour.
            Text(title).foregroundStyle(tint)
            Text(count, format: .number)
                .monospacedDigit()
                .foregroundStyle(Color(.tertiaryLabel))
        }
        .pinnedHeader()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(title), ^[\(count) session](inflect: true)"))
        .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// A section header the list pins while its rows scroll under it, so it needs a ground of its own.
    func pinnedHeader() -> some View { modifier(PinnedHeader()) }
}

extension View {
    /// A row's text at the size the person chose (see `SystemTypeSize`).
    func rowTypeSize() -> some View { modifier(RowTypeSize()) }
}

private struct PinnedHeader: ViewModifier {
    static let fade: CGFloat = 12
    /// Set only in the iPad sidebar.
    @Environment(\.sidebarSelection) private var sidebar

    func body(content: Content) -> some View {
        if sidebar != nil {
            // Inset grouped there (see `SessionListStyle`): nothing pins, and the system places the header.
            content.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(Color(.systemBackground))
                // A row passing under the pinned header softens away instead of being cut through its letters. The fade
                // hangs below the header's frame (the list draws the frame itself opaque), where an unpinned header has
                // only its first row's top inset.
                .background(alignment: .bottom) {
                    LinearGradient(colors: [Color(.systemBackground), Color(.systemBackground).opacity(0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fade)
                        .offset(y: Self.fade)
                        .allowsHitTesting(false)
                }
                .listRowInsets(EdgeInsets())
        }
    }
}

/// Plain on the phone, so a phase's header stays in sight over its rows. The iPad sidebar is glass, which no ground a
/// pinned header could have matches (a flat colour or a material each shows as a band), so it stays inset grouped.
struct SessionListStyle: ViewModifier {
    @Environment(\.sidebarSelection) private var sidebar

    func body(content: Content) -> some View {
        if sidebar != nil {
            content.listStyle(.insetGrouped)
        } else {
            content.listStyle(.plain)
        }
    }
}

private struct RowTypeSize: ViewModifier {
    @Environment(\.rowTypeSize) private var chosen
    @Environment(\.dynamicTypeSize) private var size

    func body(content: Content) -> some View { content.environment(\.dynamicTypeSize, chosen ?? size) }
}

extension EnvironmentValues {
    /// What tells the rows of the Mac being drawn apart, worked out once for all of them.
    @Entry var rowContext = RowContext()
    /// The text size the person chose, for the rows; nil outside the session list.
    @Entry var rowTypeSize: DynamicTypeSize?
    /// The rows' Mac has been out of reach past `ListFade`'s delay.
    @Entry var rowsFaded = false
}

/// The app holds text at xxLarge for screens not laid out past it. Session rows and the cards among them go one step
/// further, to `ceiling`; past it a phone would show fewer sessions than it did when the list stopped at xxLarge. Read
/// once for the list, not once a row.
struct SystemTypeSize: ViewModifier {
    static let ceiling = DynamicTypeSize.xxxLarge
    @State private var size = Self.current

    private static var current: DynamicTypeSize { min(DynamicTypeSize(UIApplication.shared.preferredContentSizeCategory) ?? .large, ceiling) }

    func body(content: Content) -> some View {
        content
            .environment(\.rowTypeSize, size)
            .onReceive(NotificationCenter.default.publisher(for: UIContentSizeCategory.didChangeNotification)) { _ in size = Self.current }
    }
}

/// Follows `ListFade`: true once the Mac has been out of reach past the delay, false the moment it answers again.
struct FadeFollower: ViewModifier {
    let state: MacConnection.State
    @Binding var faded: Bool

    func body(content: Content) -> some View {
        content.task(id: state) {
            guard let delay = ListFade.delay(state) else {
                faded = false
                return
            }
            if delay > .zero { try? await Task.sleep(for: delay) }
            if !Task.isCancelled { faded = true }
        }
    }
}

/// A setup card among the rows. The plain list has no ground to set it apart, so it gets its own rounded one; the iPad's
/// inset grouped list draws one already.
struct SetupCard: ViewModifier {
    @Environment(\.sidebarSelection) private var sidebar

    func body(content: Content) -> some View {
        if sidebar != nil {
            content
        } else {
            content
                .listRowBackground(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                        .padding(.horizontal, Space.m)
                        .padding(.vertical, Space.xs)
                )
                .listRowInsets(EdgeInsets(top: Space.xl, leading: Space.m * 2, bottom: Space.xl, trailing: Space.m * 2))
                .listRowSeparator(.hidden)
                .listSectionSeparator(.hidden)
        }
    }
}
