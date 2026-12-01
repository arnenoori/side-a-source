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
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { IslandLeading(state: state).dynamicTypeSize(...DynamicTypeSize.xxLarge) }
                DynamicIslandExpandedRegion(.trailing) { IslandTrailing(state: state).dynamicTypeSize(...DynamicTypeSize.xxLarge) }
                DynamicIslandExpandedRegion(.center) { IslandCenter(state: state).dynamicTypeSize(...DynamicTypeSize.xxLarge) }
                DynamicIslandExpandedRegion(.bottom) { IslandBottom(state: state).dynamicTypeSize(...DynamicTypeSize.xxLarge) }
            } compactLeading: {
                ActivityDisc(waiting: state.waiting > 0)
            } compactTrailing: {
                CompactTrailing(state: state).dynamicTypeSize(...DynamicTypeSize.xxLarge)
            } minimal: {
                MinimalActivity(state: state)
            }
            .widgetURL(ActivityWords(state: state).url)
        }
        .supplementalActivityFamilies([.small])
    }
}

struct IslandLeading: View {
    let state: MacActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 6) {
            ActivityDisc(waiting: false)
            Text("\(state.working) working")
                .font(.caption.monospacedDigit())
                .contentTransition(.numericText())
        }
        .padding(.leading, 4)
    }
}

struct IslandTrailing: View {
    let state: MacActivityAttributes.ContentState

    var body: some View {
        if let limit = ActivityWords(state: state).limit {
            LimitReadout(limit: limit).padding(.trailing, 4)
        }
    }
}

struct IslandCenter: View {
    let state: MacActivityAttributes.ContentState

    var body: some View {
        if let request = ActivityWords(state: state).request {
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

    var body: some View {
        if let request = ActivityWords(state: state).request {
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

    var body: some View {
        if state.waiting > 0 {
            Label("\(state.waiting)", systemImage: "hand.raised.fill")
                .labelStyle(.titleAndIcon)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(activityAmber)
                .contentTransition(.numericText(value: Double(state.waiting)))
        } else {
            Text("\(state.working)").font(.caption.monospacedDigit()).contentTransition(.numericText())
        }
    }
}

struct MinimalActivity: View {
    let state: MacActivityAttributes.ContentState

    var body: some View {
        if state.waiting > 0 {
            Circle().fill(activityAmber).frame(width: 8, height: 8)
        } else {
            ActivityDisc(waiting: false)
        }
    }
}

struct ActivityWords {
    let request: PushPayload?
    let limit: WidgetSnapshot.Limit?
    let macName: String?
    let url: URL?

    init(state: MacActivityAttributes.ContentState) {
        let snapshot = WidgetSnapshot.load()
        request = state.topRequest.flatMap(PushCache.load).flatMap { try? JSONDecoder.reader().decode(PushPayload.self, from: $0) }
        limit = snapshot?.tightest
        macName = snapshot?.macName
        url = request.flatMap { request in request.rid.flatMap { URL(string: "sidea-remote://request/\(request.mac)/\($0)") } }
    }
}

struct LockScreenActivity: View {
    let state: MacActivityAttributes.ContentState
    let stale: Bool

    var body: some View {
        let words = ActivityWords(state: state)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ActivityDisc(waiting: state.waiting > 0)
                Text("\(Text("\(state.working) working"))\(Text(state.waiting > 0 ? " · \(state.waiting) needs you" : "").foregroundStyle(activityAmber))")
                .font(.headline.monospacedDigit())
                .contentTransition(.numericText())
                Spacer(minLength: 0)
                if stale { Text("Not updated").font(.caption).foregroundStyle(.secondary) }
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
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(left), total: 100).tint(LimitRings.Palette(accent: Accent.current).color(LimitLevel(left: left)))
                    Text("\(limit.account) \(limit.window) \(Remaining.text(left))" + (limit.resetsAt.map { " · resets \($0.formatted(date: .omitted, time: .shortened))" } ?? ""))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .widgetURL(words.url)
        // A Live Activity has a fixed height; past this, text would push its buttons out.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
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
        Text(RequestText.visible(request.title ?? "Needs you")).font(.subheadline.weight(.semibold)).lineLimit(1)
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
                    Capsule().fill(LimitRings.Palette(accent: Accent.current).color(LimitLevel(left: left)))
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
