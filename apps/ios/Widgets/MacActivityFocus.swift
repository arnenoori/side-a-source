import SideARemoteShared
import SwiftUI

/// What the Live Activity shows, from its state and the words this phone has for its focus: the request when one needs
/// you, else the session the Mac named (working, with its timer; or done, with Reply), else the counts, as a Mac or relay
/// without `activity.focus` sends them, or the limit when nothing runs.
struct ActivityShown: Equatable {
    enum Mode: Equatable { case needsYou, working, done, counts }

    /// A step the app saw longer ago than this is left out: the Mac never sends one, so it can only be as new as the app's.
    static let stepFresh: TimeInterval = 120
    /// A FINISHED notification is sent as the turn ends, or later; one from more than this before is an earlier turn's.
    static let summarySlack: TimeInterval = 2

    var mode: Mode
    /// The focused session's title; nil when this phone has no words for it yet.
    var title: String?
    var step: String?
    var summary: String?
    var since: Date?
    var session: URL?
    var reply: URL?
    /// Sessions working besides the focus.
    var others = 0

    init(mode: Mode) { self.mode = mode }

    init(state: MacActivityAttributes.ContentState, words: ActivityFocusCache.Words?, now: Date) {
        guard state.waiting == 0 else { self.init(mode: .needsYou); return }
        guard let since = state.focusSince, state.focus != nil, let phase = state.focusPhase, phase == "working" || phase == "done" else {
            self.init(mode: .counts)
            return
        }
        self.init(mode: phase == "done" ? .done : .working)
        // A start in the future, from a clock or a Mac gone wrong, would make the timer's range impossible.
        self.since = min(since, now)
        title = words?.title.flatMap { $0.isEmpty ? nil : $0 }
        session = words.flatMap { Self.link("session", $0) }
        if mode == .working {
            others = max(state.working - 1, 0)
            if let entry = words?.entry, let step = entry.step, let seen = entry.stepAt, seen >= since.addingTimeInterval(-1),
               now.timeIntervalSince(seen) <= Self.stepFresh {
                self.step = step
            }
        } else {
            others = state.working
            reply = words.flatMap { Self.link("compose", $0) }
            if let done = words?.done, done.finishedAt >= since.addingTimeInterval(-Self.summarySlack) {
                summary = done.summary.flatMap { $0.isEmpty ? nil : $0 }
            }
        }
    }

    /// `sidea-remote://<route>/<mac>/<session>`; a session id is the Mac's, so it is escaped for the path.
    static func link(_ route: String, _ words: ActivityFocusCache.Words) -> URL? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        guard let mac = words.mac?.addingPercentEncoding(withAllowedCharacters: allowed),
              let session = words.session?.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "sidea-remote://\(route)/\(mac)/\(session)")
    }

    /// Under the title on the Lock Screen: the step while it's fresh, or the summary, and how many others work.
    var line: String? {
        let others = others > 0 ? (mode == .done ? "\(others) working" : "\(others) more working") : nil
        let parts = [detail, others].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The step or the summary alone: the island says the count above it.
    var detail: String? { mode == .done ? summary : step }

    func headline(working: Int) -> String {
        switch mode {
        case .done: title.map { "Done · \($0)" } ?? "Done"
        default: title ?? "\(working) working"
        }
    }
}

extension EnvironmentValues {
    /// The card is the demo's: its words come from the demo's own store.
    @Entry var activityDemo = false
}

/// How faint a stale card's glyph is: there, but plainly not live.
let staleOpacity = 0.4

/// What a card that stopped updating says in place of its timer or its state. Not when it last was: the view is told only
/// that it's stale, and ActivityKit in the widget's process doesn't list the activity whose stale date would say.
struct StaleNote: View {
    var body: some View {
        Text("Not updated")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

/// The compact and minimal island's sign of a card that stopped updating, in place of a number that looks live.
struct StaleGlyph: View {
    var body: some View {
        Image(systemName: "clock")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityLabel("Not updated")
    }
}

/// The time since the focused turn started, ticking on its own: no update is sent for it.
struct FocusTimer: View {
    let since: Date

    var body: some View {
        Text(timerInterval: since...Date.distantFuture, countsDown: false)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .lineLimit(1)
            // Drawn once per update, so a turn that crosses a width between updates shrinks to fit rather than wrapping.
            .minimumScaleFactor(0.7)
    }

    /// Wide enough for its digits and colons, "14:12" or "1:04:13"; `digit` is one digit's width in its font.
    static func width(since: Date, now: Date, digit: CGFloat) -> CGFloat {
        digit * (now.timeIntervalSince(since) >= 3600 ? 7.2 : 5)
    }
}

let activityGreen = Color(UIColor { $0.userInterfaceStyle == .dark ? .systemGreen : UIColor(red: 0.13, green: 0.55, blue: 0.24, alpha: 1) })

/// The limit's colour here: the accent, red only once it's out, so amber on the card only ever means something needs you.
func activityLimitColor(left: Int) -> Color {
    LimitLevel(left: left) == .out ? .red : Accent.current.color
}

/// The glyph a finished turn wears where the disc would be.
struct DoneGlyph: View {
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(activityGreen)
            .accessibilityLabel("Side A, done")
    }
}

/// How much of the tightest limit is left, as a ring: the card's glyph when nothing works or waits.
struct LimitRing: View {
    let left: Int
    var size: CGFloat = 20

    var body: some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.25), lineWidth: 2.5)
            Circle().trim(from: 0, to: CGFloat(left) / 100)
                .stroke(activityLimitColor(left: left), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size - 2.5, height: size - 2.5)
        .frame(width: size, height: size)
        .accessibilityLabel("\(left)% left")
    }
}

/// Opens that session's composer.
struct ReplyLink: View {
    let url: URL
    var wide = false

    var body: some View {
        Link(destination: url) {
            Label("Reply", systemImage: "arrowshape.turn.up.left.fill")
                .labelStyle(.titleAndIcon)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .frame(maxWidth: wide ? .infinity : nil)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                // On the island, the done colour, as the system's own activities tint their actions.
                .background(wide ? AnyShapeStyle(activityGreen.opacity(0.3)) : AnyShapeStyle(.primary.opacity(0.14)), in: .capsule)
        }
        .foregroundStyle(.primary)
        .accessibilityLabel("Reply")
    }
}

/// The Lock Screen's first row for a working or finished focus.
struct FocusRow: View {
    let shown: ActivityShown
    let working: Int
    let stale: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                if shown.mode == .done { DoneGlyph() } else { ActivityDisc(waiting: false).opacity(stale ? staleOpacity : 1) }
            }
            // Centred on the title's capitals, however many lines follow it.
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + capHalf }
            VStack(alignment: .leading, spacing: 2) {
                Text(shown.headline(working: working))
                    .font(.headline)
                    .lineLimit(1)
                if let line = shown.line {
                    Text(line)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(shown.mode == .done ? 2 : 1)
                }
            }
            .accessibilityElement(children: .combine)
            .layoutPriority(1)
            Spacer(minLength: 8)
            if let reply = shown.reply {
                ReplyLink(url: reply)
            } else if stale {
                // A timer from a Mac that stopped updating would keep counting for a turn that may have ended.
                StaleNote().fixedSize()
            } else if shown.mode == .working, let since = shown.since {
                FocusTimer(since: since)
                    .font(.headline)
                    .frame(width: FocusTimer.width(since: since, now: .now, digit: digit), alignment: .trailing)
                    .accessibilityLabel(Text("Working for \(Text(timerInterval: since...Date.distantFuture, countsDown: false))"))
            }
        }
    }

    @ScaledMetric(relativeTo: .headline) private var digit: CGFloat = 10.5
    @ScaledMetric(relativeTo: .headline) private var capHalf: CGFloat = 6
}

/// The Dynamic Island's bottom for a working or finished focus: the step or the summary, Reply once done, and the limit
/// when there are no words to show.
struct FocusIslandBottom: View {
    let shown: ActivityShown
    let limit: WidgetSnapshot.Limit?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let detail = shown.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(shown.mode == .done ? 2 : 1)
                    .frame(maxWidth: .infinity, alignment: shown.mode == .done ? .leading : .center)
            } else if shown.mode == .working, let limit {
                LimitLine(limit: limit).frame(maxWidth: .infinity)
            }
            if shown.mode == .done, let reply = shown.reply { ReplyLink(url: reply, wide: true) }
        }
    }
}

/// "Work 5h 18% left · resets 2:14 PM", in the card's footer and where the island has room.
struct LimitLine: View {
    let limit: WidgetSnapshot.Limit
    var resetsOnly = false

    var body: some View {
        let left = Remaining.left(used: limit.percent)
        let resets = limit.resetsAt.map { $0.formatted(date: .omitted, time: .shortened) }
        Text(resetsOnly ? resets.map { "Resets \($0)" } ?? "" : "\(limit.account) \(limit.window) \(Remaining.text(left))" + (resets.map { " · resets \($0)" } ?? ""))
            .font(.caption.monospacedDigit())
            // Secondary is too faint on the Lock Screen's material for the one line that says when a limit comes back.
            .foregroundStyle(.primary.opacity(0.8))
            .lineLimit(1)
    }
}
