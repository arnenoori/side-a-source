import ActivityKit
import AppIntents
import SideAProtocol
import SideARemoteShared
import SwiftUI
import WidgetKit

/// The Live Activity: counts from the push, words from the phone's own caches. The top
/// request's words come from the Service Extension's decrypted copy; without one it says "1 needs you"
/// and opens the app.
struct MacActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MacActivityAttributes.self) { context in
            LockScreenActivity(state: context.state, stale: context.isStale)
                .activityBackgroundTint(nil)
                .environment(\.activityDemo, context.attributes.macID == PushOpener.demoMac)
        } dynamicIsland: { context in
            let state = context.state, stale = context.isStale
            let demo = context.attributes.macID == PushOpener.demoMac
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { IslandLeading(state: state, stale: stale).island(demo: demo) }
                DynamicIslandExpandedRegion(.trailing) { IslandTrailing(state: state, stale: stale).island(demo: demo) }
                DynamicIslandExpandedRegion(.center) { IslandCenter(state: state).island(demo: demo) }
                DynamicIslandExpandedRegion(.bottom) { IslandBottom(state: state).island(demo: demo) }
            } compactLeading: {
                ActivityGlyph(state: state, stale: stale).environment(\.activityDemo, demo)
            } compactTrailing: {
                CompactTrailing(state: state, stale: stale).island(demo: demo)
            } minimal: {
                MinimalActivity(state: state, stale: stale).environment(\.activityDemo, demo)
            }
            .widgetURL(ActivityWords(state: state, demo: demo).url)
        }
        .supplementalActivityFamilies([.small])
    }
}

private extension View {
    func island(demo: Bool) -> some View {
        dynamicTypeSize(...DynamicTypeSize.xxLarge).environment(\.activityDemo, demo)
    }
}

/// Nothing works or waits, and no turn just finished: the limit is the news, and a count would only say "0".
private func idle(_ state: MacActivityAttributes.ContentState, _ shown: ActivityShown) -> Bool {
    state.working + state.waiting == 0 && shown.mode == .counts
}

struct IslandLeading: View {
    let state: MacActivityAttributes.ContentState
    var stale = false
    @Environment(\.activityDemo) private var demo
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let words = ActivityWords(state: state, demo: demo)
        HStack(spacing: 6) {
            if words.shown.mode == .done {
                DoneGlyph().transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                Text("Done").font(.caption.weight(.semibold))
            } else if idle(state, words.shown), let limit = words.limit {
                let left = Remaining.left(used: limit.percent)
                LimitRing(left: left).opacity(stale ? staleOpacity : 1)
                Text("\(limit.window) \(Remaining.text(left))").font(.caption.monospacedDigit())
            } else {
                ActivityDisc(waiting: false).opacity(stale ? staleOpacity : 1)
                if state.working > 0 {
                    Text("\(state.working) working")
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }
            }
        }
        .padding(.leading, 4)
    }
}

struct IslandTrailing: View {
    let state: MacActivityAttributes.ContentState
    let stale: Bool
    @Environment(\.activityDemo) private var demo
    @ScaledMetric(relativeTo: .title3) private var digit: CGFloat = 12

    var body: some View {
        let words = ActivityWords(state: state, demo: demo, stale: stale)
        if words.shown.mode == .working, let since = words.shown.since {
            FocusTimer(since: since)
                .font(.title3.weight(.semibold))
                .frame(width: FocusTimer.width(since: since, now: .now, digit: digit), alignment: .trailing)
                .padding(.trailing, 4)
        } else if stale, words.shown.mode != .done {
            StaleNote().padding(.trailing, 4)
        } else if idle(state, words.shown) {
            // The leading side says what's left; this, when it comes back.
            if let limit = words.limit, limit.resetsAt != nil { LimitLine(limit: limit, resetsOnly: true).padding(.trailing, 4) }
        } else if let limit = words.limit {
            LimitReadout(limit: limit).padding(.trailing, 4)
        }
    }
}

struct IslandCenter: View {
    let state: MacActivityAttributes.ContentState
    @Environment(\.activityDemo) private var demo

    var body: some View {
        let words = ActivityWords(state: state, demo: demo)
        // A working session with no words yet would only repeat the count the leading region says.
        if words.shown.mode == .done || (words.shown.mode == .working && words.shown.title != nil) {
            Text(words.shown.title ?? "A session finished")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .padding(.top, 10)
        } else if let request = words.request {
            HStack(spacing: 6) {
                Text(RequestText.visible([request.title, request.subtitle].compactMap { $0 }.joined(separator: " · ")))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let risk = request.riskWords { ActivityRisk(text: risk) }
            }
        } else if state.waiting > 0 {
            Text("\(state.waiting) needs you").font(.subheadline.weight(.semibold).monospacedDigit()).foregroundStyle(activityAmber)
                .contentTransition(.numericText(value: Double(state.waiting)))
        }
    }
}

struct IslandBottom: View {
    let state: MacActivityAttributes.ContentState
    @Environment(\.activityDemo) private var demo

    var body: some View {
        let words = ActivityWords(state: state, demo: demo)
        let shown = words.shown
        if shown.mode == .working || shown.mode == .done {
            // With no step to show, the limit; with nothing at all, no region, so no empty band under the title.
            let limit = shown.mode == .working && shown.detail == nil ? words.limit : nil
            if shown.detail != nil || shown.reply != nil || limit != nil { FocusIslandBottom(shown: shown, limit: limit) }
        } else if let request = words.request {
            // Allow only under the whole command; one that can't fit here is cut, and Open takes it to the app.
            ViewThatFits(in: .vertical) {
                bottom(request, whole: true)
                bottom(request, whole: false)
            }
            .frame(maxHeight: limit)
        }
    }

    @ScaledMetric(relativeTo: .caption) private var limit: CGFloat = 96

    private func bottom(_ request: PushPayload, whole: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let body = request.body {
                Text(RequestText.visible(body)).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(whole ? nil : 2)
                    .fixedSize(horizontal: false, vertical: whole)
            }
            RequestButtons(request: request, requestID: state.topRequest ?? "", openOnly: !whole)
        }
    }
}

struct CompactTrailing: View {
    let state: MacActivityAttributes.ContentState
    let stale: Bool
    @Environment(\.activityDemo) private var demo
    @ScaledMetric(relativeTo: .caption) private var digit: CGFloat = 7.4

    var body: some View {
        let words = ActivityWords(state: state, demo: demo, stale: stale)
        let shown = words.shown
        if shown.mode == .working, let since = shown.since {
            FocusTimer(since: since)
                .font(.caption.weight(.semibold))
                .frame(width: FocusTimer.width(since: since, now: .now, digit: digit), alignment: .trailing)
        } else if shown.mode == .done {
            Text("Done").font(.caption.weight(.semibold)).foregroundStyle(activityGreen)
        } else if stale {
            StaleGlyph()
        } else if state.waiting > 0 {
            Label("\(state.waiting)", systemImage: "hand.raised.fill")
                .labelStyle(.titleAndIcon)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(activityAmber)
                .contentTransition(.numericText(value: Double(state.waiting)))
        } else if state.working > 0 {
            Text("\(state.working)").font(.caption.monospacedDigit()).contentTransition(.numericText())
        } else if let limit = words.limit {
            let left = Remaining.left(used: limit.percent)
            Text("\(left)%")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(activityLimitColor(left: left))
                .accessibilityLabel(Remaining.text(left))
        }
    }
}

struct MinimalActivity: View {
    let state: MacActivityAttributes.ContentState
    var stale = false
    @Environment(\.activityDemo) private var demo

    var body: some View {
        let words = ActivityWords(state: state, demo: demo)
        if stale, words.shown.mode != .done {
            StaleGlyph()
        } else if state.waiting > 0 {
            Image(systemName: "hand.raised.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(activityAmber)
                .accessibilityLabel("Side A, needs you")
        } else if words.shown.mode == .done {
            DoneGlyph()
        } else if idle(state, words.shown), let limit = words.limit {
            LimitRing(left: Remaining.left(used: limit.percent))
        } else {
            ActivityDisc(waiting: false).opacity(state.working > 0 ? 1 : 0.5)
        }
    }
}

/// The island's leading glyph: the disc, its amber dot when something waits, a check when the focus finished, or the
/// limit's ring when nothing runs.
struct ActivityGlyph: View {
    let state: MacActivityAttributes.ContentState
    var stale = false
    @Environment(\.activityDemo) private var demo
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let words = ActivityWords(state: state, demo: demo)
        if state.waiting == 0, words.shown.mode == .done {
            DoneGlyph().transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
        } else if idle(state, words.shown), let limit = words.limit {
            LimitRing(left: Remaining.left(used: limit.percent)).opacity(stale ? staleOpacity : 1)
        } else {
            // A card that stopped updating can't say something waits.
            ActivityDisc(waiting: state.waiting > 0 && !stale).opacity(stale ? staleOpacity : 1)
        }
    }
}

struct ActivityWords {
    let request: PushPayload?
    let limit: WidgetSnapshot.Limit?
    let macName: String?
    let url: URL?
    let shown: ActivityShown

    /// `demo`: the card `--demo-activity-focus` or the gallery made, whose words are in the demo's own store.
    init(state: MacActivityAttributes.ContentState, demo: Bool = false, stale: Bool = false) {
        let snapshot = WidgetSnapshot.load()
        request = state.topRequest.flatMap(PushCache.load).flatMap { try? JSONDecoder.reader().decode(PushPayload.self, from: $0) }
        limit = snapshot?.tightest
        macName = snapshot?.macName
        var shown = ActivityShown(state: state, words: state.focus.flatMap { ActivityFocusCache.words($0, in: ActivityFocusCache.root(demo: demo)) },
                                  now: .now)
        // A Mac that stopped updating may have finished the turn the timer would go on counting.
        if stale, shown.mode == .working { shown.since = nil }
        self.shown = shown
        url = request.flatMap { request in request.rid.flatMap { URL(string: "sidea-remote://request/\(request.mac)/\($0)") } } ?? shown.session
    }
}

struct LockScreenActivity: View {
    let state: MacActivityAttributes.ContentState
    let stale: Bool
    @Environment(\.activityDemo) private var demo
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let words = ActivityWords(state: state, demo: demo, stale: stale)
        let quiet = idle(state, words.shown) && words.limit != nil
        VStack(alignment: .leading, spacing: 10) {
            if words.shown.mode == .working || words.shown.mode == .done {
                FocusRow(shown: words.shown, working: state.working, stale: stale)
            } else if !quiet {
                // Beside a request, the counts are context: the request's own words are the headline.
                HStack(spacing: 8) {
                    ActivityDisc(waiting: state.waiting > 0 && !stale).opacity(stale ? staleOpacity : 1)
                    counts.font((words.request == nil ? Font.headline : .subheadline).monospacedDigit())
                        .contentTransition(reduceMotion ? .identity : .numericText())
                    Spacer(minLength: 0)
                    if stale { StaleNote().fixedSize() }
                }
            }
            if let request = words.request {
                // One row, so the card stays inside the Lock Screen's 160 pt. Allow only beside the whole command;
                // one too long for the row is cut, and Open takes it to the app.
                ViewThatFits(in: .vertical) {
                    requestRow(request, whole: true)
                    requestRow(request, whole: false)
                }
                .frame(maxHeight: rowLimit)
            }
            if let limit = words.limit {
                let left = Remaining.left(used: limit.percent)
                VStack(alignment: .leading, spacing: quiet ? 8 : 4) {
                    if quiet {
                        Text("\(limit.account) \(limit.window) \(Remaining.text(left))").font(.headline.monospacedDigit())
                    }
                    ProgressView(value: Double(left), total: 100).tint(activityLimitColor(left: left))
                    if !quiet || limit.resetsAt != nil { LimitLine(limit: limit, resetsOnly: quiet) }
                }
            }
        }
        .padding(16)
        .widgetURL(words.url)
        // A Live Activity has a fixed height; past this, text would push its buttons out.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    /// "3 working · 1 needs you", never "0 working".
    private var counts: Text {
        let working = state.working > 0 ? Text("\(state.working) working") : nil
        let waiting = state.waiting > 0 ? Text("\(state.waiting) needs you").foregroundStyle(activityAmber) : nil
        switch (working, waiting) {
        case let (working?, waiting?): return Text("\(working)\(Text(" · ").foregroundStyle(.secondary))\(waiting)")
        case let (working?, nil): return working
        case let (nil, waiting?): return waiting
        case (nil, nil): return Text("")
        }
    }

    /// The title and up to two lines of command: past that, the card would outgrow the Lock Screen.
    @ScaledMetric(relativeTo: .caption) private var rowLimit: CGFloat = 54

    private func requestRow(_ request: PushPayload, whole: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            RequestWords(request: request, whole: whole)
            Spacer(minLength: 0)
            RequestButtons(request: request, requestID: state.topRequest ?? "", compact: true, openOnly: !whole)
        }
    }
}

private struct RequestWords: View {
    let request: PushPayload
    var whole = true

    private var title: some View {
        Text(RequestText.visible(request.title ?? "Needs you")).font(.headline).lineLimit(1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Beside the buttons there's room for the title or the risk; the risk is the one that can't go.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    title.fixedSize()
                    if let risk = request.riskWords { ActivityRisk(text: risk) }
                }
                if let risk = request.riskWords { ActivityRisk(text: risk) } else { title }
            }
            if let body = request.body {
                Text(RequestText.visible(body)).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(whole ? nil : 2)
                    .fixedSize(horizontal: false, vertical: whole)
            }
        }
    }
}

/// Deny, then Allow by the request's gate: runs locked for `lockScreen`, asks to unlock for `unlock`,
/// and for `biometric` becomes Open, which the app answers with Face ID.
private struct RequestButtons: View {
    let request: PushPayload
    let requestID: String
    var compact = false
    /// The words shown are cut, here or by the Mac: Allow waits for the app, where all of it shows.
    var openOnly = false

    var body: some View {
        HStack(spacing: 8) {
            Button(intent: DenyRequestIntent(requestID: requestID, macID: request.mac)) {
                label("Deny").foregroundStyle(.primary)
            }
            .buttonStyle(.bordered)
            .tint(.secondary)
            switch openOnly || request.full == false ? nil : request.gate == .lockScreen && !PushOpener.allowsLocked(request) ? .unlock : request.gate {
            case .lockScreen?:
                Button(intent: AllowSafeRequestIntent(requestID: requestID, macID: request.mac)) { prominent("Allow") }
                    .buttonStyle(.borderedProminent)
                    .tint(allowAmber)
            case .unlock?:
                Button(intent: AnswerRequestIntent(requestID: requestID, macID: request.mac)) { prominent("Allow") }
                    .buttonStyle(.borderedProminent)
                    .tint(allowAmber)
            default:
                Link(destination: URL(string: "sidea-remote://request/\(request.mac)/\(requestID)")!) {
                    prominent("Open")
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(allowAmber, in: .capsule)
                }
            }
        }
        .buttonBorderShape(.capsule)
        .font(.subheadline)
    }

    private func label(_ title: String) -> some View {
        Text(title).lineLimit(1).fixedSize().frame(maxWidth: compact ? nil : .infinity)
    }

    /// The app's Allow: amber with a black label in either appearance.
    private func prominent(_ title: String) -> some View {
        label(title).fontWeight(.semibold).foregroundStyle(Color.black)
    }
}

private struct LimitReadout: View {
    let limit: WidgetSnapshot.Limit

    var body: some View {
        let left = Remaining.left(used: limit.percent)
        VStack(alignment: .trailing, spacing: 3) {
            Text("\(limit.window) \(Remaining.text(left))").font(.caption.monospacedDigit())
            Capsule().fill(.quaternary).frame(width: 44, height: 2)
                .overlay(alignment: .leading) {
                    Capsule().fill(activityLimitColor(left: left))
                        .frame(width: 44 * CGFloat(left) / 100, height: 2)
                }
        }
    }
}

/// What makes the request risky, as the app's card says it: a force-push reads as one before Open is tapped.
private struct ActivityRisk: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(activityRed)
            .lineLimit(1)
            // The title gives way first.
            .layoutPriority(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Risk: \(text)")
    }
}

private extension PushPayload {
    /// Why it's risky, when it's destructive or Allow asks for Face ID: Allow is never on the Lock Screen for these.
    var riskWords: String? {
        guard risk == .destructive || gate == .biometric else { return nil }
        return RequestText.visible(riskReason ?? "Destructive")
    }
}

let activityAmber = Color("AmberText")
private let allowAmber = Color("Amber")
/// The app's risk red: the system red in dark, deeper in light, where the system red is under 4:1.
private let activityRed = Color(UIColor { $0.userInterfaceStyle == .dark ? .systemRed : UIColor(red: 0.84, green: 0, blue: 0.08, alpha: 1) })

/// The disc, drawn static: Live Activity views are snapshots and can't spin. Amber dot when waiting.
struct ActivityDisc: View {
    let waiting: Bool

    var body: some View {
        ZStack {
            Circle().fill(.primary.opacity(0.3))
            Circle().strokeBorder(.primary.opacity(0.6), lineWidth: 1.2)
            Circle().fill(.primary).frame(width: 6)
        }
        .frame(width: 20, height: 20)
        .overlay(alignment: .topTrailing) {
            if waiting { Circle().fill(activityAmber).frame(width: 6, height: 6).offset(x: 1, y: -1) }
        }
        .accessibilityLabel(waiting ? "Side A, needs you" : "Side A")
    }
}

#Preview("Lock Screen", as: .content, using: MacActivityAttributes(macID: "m")) {
    MacActivityWidget()
} contentStates: {
    MacActivityAttributes.ContentState(working: 3, waiting: 1, topRequest: "r1", tightestPercent: 82)
    MacActivityAttributes.ContentState(working: 2, waiting: 0)
}
