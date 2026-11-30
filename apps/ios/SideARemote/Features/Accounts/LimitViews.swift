import SideAProtocol
import SideARemoteShared
import SwiftUI

extension EnvironmentValues {
    /// 0 until Accounts first appears, then 1, so the rings sweep in once rather than every time a row scrolls back.
    @Entry var ringReveal: Double = 1
}

/// The account in use: its rings, led by the limit that binds ("18% left, resets in 2h 14m"), then the others by how
/// little is left, each with a key to its ring.
struct LimitHero: View {
    enum Style { case card, detail }

    let gauge: AccountGauge
    let now: Date
    /// The Mac is out of reach, so these are the last values it sent; its banner says since when.
    var cached = false
    var style = Style.card
    @Environment(\.ringReveal) private var reveal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @ScaledMetric(relativeTo: .title2) private var cardSide: CGFloat = 116
    @ScaledMetric(relativeTo: .title2) private var detailSide: CGFloat = 180

    private var palette: LimitRings.Palette { LimitRings.Palette(accent: accent) }

    var body: some View {
        switch style {
        case .card: card
        case .detail: detail
        }
    }

    /// On the account's own page the rows below give each figure and reset, so the rings stand alone, larger.
    private var detail: some View {
        VStack(spacing: Space.m) {
            header
            LimitRings(gauge.rings, palette: palette, reveal: reveal, dimmed: gauge.asOf != nil || cached)
                .frame(width: detailSide, height: detailSide)
                .animation(reduceMotion ? nil : .smooth(duration: 0.6), value: gauge.readings)
            if let asOf = gauge.asOf {
                Label("As of \(Formatting.at(asOf, now: now))", systemImage: "clock.arrow.circlepath")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Space.xs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.spoken(now: now, hero: true))
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            header
            if let status = gauge.status, status.tone != .plain {
                Label(status.text, systemImage: "exclamationmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.text(status.tone == .alarm ? .out : .near))
            }
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.m))
                : AnyLayout(HStackLayout(alignment: .center, spacing: Space.m))
            layout {
                LimitRings(gauge.rings, palette: palette, reveal: reveal, dimmed: gauge.asOf != nil || cached)
                    .frame(width: cardSide, height: cardSide)
                VStack(alignment: .leading, spacing: Space.s) {
                    lead
                    others
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.6), value: gauge.readings)
            if let asOf = gauge.asOf {
                Label("As of \(Formatting.at(asOf, now: now))", systemImage: "clock.arrow.circlepath")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, Space.xs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.spoken(now: now, hero: true) + (gauge.asOf.map { ", as of \($0.formatted(date: .omitted, time: .shortened))" } ?? ""))
    }

    @ViewBuilder private var header: some View {
        let plan = RotationText.plan(gauge.account)
        if style == .card || plan != nil || gauge.account.active {
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                if style == .card {
                    Text(gauge.account.name).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                }
                if let plan { PlanBadge(text: plan) }
                Spacer(minLength: Space.xs)
                if gauge.account.active { InUseBadge() }
            }
        }
    }

    @ViewBuilder private var lead: some View {
        if let tightest = gauge.tightest {
            let level = gauge.headline.level
            VStack(alignment: .leading, spacing: 2) {
                key(tightest, level: level)
                Text(gauge.headline.text)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .fontDesign(.rounded)
                    .foregroundStyle(palette.text(level))
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(tightest.left ?? 0)))
                if let detail = gauge.leadDetail(now: now) {
                    Text(detail).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }

    /// The other limits, one line each; where the card is wide, each says when it resets too.
    private var others: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ForEach(gauge.ordered.dropFirst()) { reading in
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.xs) {
                        key(reading, level: reading.level)
                        Spacer(minLength: Space.xs)
                        value(reading)
                        if let resets = reading.resets(now: now) {
                            Text(resets).font(.footnote.monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 150, alignment: .trailing)
                        }
                    }
                    HStack(spacing: Space.xs) {
                        key(reading, level: reading.level)
                        Spacer(minLength: Space.xs)
                        value(reading)
                    }
                    // Never "5 ho…": the figure goes under its name before either is cut.
                    VStack(alignment: .leading, spacing: 0) {
                        key(reading, level: reading.level)
                        value(reading)
                    }
                }
                .lineLimit(1)
            }
        }
    }

    private func key(_ reading: LimitReading, level: LimitLevel) -> some View {
        HStack(spacing: Space.xxs + 2) {
            if let position = gauge.ring(of: reading) {
                RingKey(position: position, of: gauge.rings.count, color: palette.color(level))
            }
            Text(reading.name).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
        }
    }

    private func value(_ reading: LimitReading) -> some View {
        Text(reading.value)
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(palette.text(reading.level))
            .contentTransition(reduceMotion ? .identity : .numericText(value: Double(reading.left ?? 0)))
    }
}

/// One limit on an account's own page: its ring key, what is left, and when it resets, on one row.
struct LimitDetailRow: View {
    let gauge: AccountGauge
    let reading: LimitReading
    let now: Date
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue

    var body: some View {
        let palette = LimitRings.Palette(accent: accent)
        HStack(spacing: Space.s) {
            if let position = gauge.ring(of: reading) {
                RingKey(position: position, of: gauge.rings.count, color: palette.color(reading.level))
            }
            Text(reading.name)
            Spacer(minLength: Space.s)
            VStack(alignment: .trailing, spacing: 2) {
                Text(reading.value).font(.body.weight(.semibold).monospacedDigit()).foregroundStyle(palette.text(reading.level))
                if let resets = reading.resets(now: now) {
                    Text(resets).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(reading.spoken(now: now))
    }
}

/// Any other account: its two main rings small, what to do if anything is wrong, else when it resets, and its room.
struct AccountRingRow: View {
    let gauge: AccountGauge
    let now: Date
    var cached = false
    @Environment(AppModel.self) private var model
    @Environment(\.ringReveal) private var reveal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @ScaledMetric(relativeTo: .body) private var ringSide: CGFloat = 34

    private var palette: LimitRings.Palette { LimitRings.Palette(accent: accent) }

    var body: some View {
        let headline = gauge.headline
        let line = gauge.status?.row(mac: model.mac.name) ?? gauge.resetLine(now: now)
        HStack(spacing: Space.s) {
            HStack(spacing: Space.s) {
                // Two rings at this size: a third would be too thin to tell apart.
                LimitRings(Array(gauge.rings.prefix(2)), palette: palette, reveal: reveal, dimmed: gauge.asOf != nil || cached)
                    .frame(width: ringSide, height: ringSide)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.6), value: gauge.readings)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Space.xxs) {
                        Text(gauge.account.name).lineLimit(1).truncationMode(.middle)
                        if let plan = RotationText.plan(gauge.account) { PlanBadge(text: plan) }
                    }
                    if let line {
                        Text(line)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(tone(gauge.status?.tone ?? .plain))
                            .lineLimit(2)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: Space.xs)
                if gauge.read {
                    Text(headline.text)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(headline.level == .normal || headline.level == .unknown ? AnyShapeStyle(.secondary)
                                         : AnyShapeStyle(palette.text(headline.level)))
                        // Whole, so at large text the name beside it wraps rather than "88%" landing above "left".
                        .fixedSize()
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(gauge.tightest?.left ?? 0)))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.6), value: headline.text)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(gauge.spoken(now: now, hero: false))
            // Reading again can't help an account that needs signing in.
            if !gauge.read, gauge.status?.needsSignIn != true { RetryButton() }
        }
        .padding(.vertical, 2)
    }

    private func tone(_ tone: AccountStatus.Tone) -> AnyShapeStyle {
        switch tone {
        case .alarm: AnyShapeStyle(palette.text(.out))
        case .warning: AnyShapeStyle(palette.text(.near))
        case .plain: AnyShapeStyle(.secondary)
        }
    }
}

/// The account in use when its limits couldn't be read: one row that says so and offers to read them again.
struct UnreadHero: View {
    let gauge: AccountGauge
    let now: Date
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @ScaledMetric(relativeTo: .body) private var ringSide: CGFloat = 34

    var body: some View {
        HStack(spacing: Space.s) {
            HStack(spacing: Space.s) {
                LimitRings(Array(gauge.rings.prefix(2)), palette: LimitRings.Palette(accent: accent)).frame(width: ringSide, height: ringSide)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Space.xxs) {
                        Text(gauge.account.name).font(.headline).lineLimit(1).truncationMode(.middle)
                        if let plan = RotationText.plan(gauge.account) { PlanBadge(text: plan) }
                        if gauge.account.active { InUseBadge() }
                    }
                    Text(gauge.status?.text ?? "Couldn't read its limits").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: Space.xs)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(gauge.spoken(now: now, hero: true))
            if gauge.status?.needsSignIn != true { RetryButton() }
        }
        .padding(.vertical, Space.xxs)
    }
}

/// Reads every account's limits again.
struct RetryButton: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @State private var reading = false

    var body: some View {
        Button {
            retry()
        } label: {
            if reading { ProgressView().controlSize(.small) } else { Text("Retry") }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .tint(Color(uiColor: accent.uiColor.readable))
        .disabled(reading)
        .needsMac()
    }

    private func retry() {
        guard let engine = model.link?.engine else { return Pill.show(MacTools.message(ToolError.demo)) }
        reading = true
        Task {
            defer { reading = false }
            do { try await engine.refreshAccounts() } catch { Pill.show("Couldn't read the limits") }
        }
    }
}

/// The week left across a provider's accounts, drawn like an account's row.
struct PoolRow: View {
    let pool: ProviderBoard.Pool
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @ScaledMetric(relativeTo: .body) private var ringSide: CGFloat = 34

    var body: some View {
        let palette = LimitRings.Palette(accent: accent)
        HStack(spacing: Space.s) {
            LimitRings([LimitRings.Ring(id: "pool", left: Double(pool.left), level: pool.level)], palette: palette)
                .frame(width: ringSide, height: ringSide)
            VStack(alignment: .leading, spacing: 2) {
                Text(pool.title)
                if let detail = pool.detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
            }
            Spacer(minLength: Space.xs)
            Text(Remaining.text(pool.left))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(pool.level == .normal ? AnyShapeStyle(.secondary) : AnyShapeStyle(palette.text(pool.level)))
                .fixedSize()
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

struct InUseBadge: View {
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue

    var body: some View {
        HStack(spacing: Space.xxs) {
            Image(systemName: "checkmark.circle.fill")
            Text("In use")
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(Color(uiColor: accent.uiColor.readable))
        .lineLimit(1)
    }
}
