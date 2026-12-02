import SideAProtocol
import SideARemoteShared
import SwiftUI

/// One quiet element for a running turn: what it does now, or the plan step it is on, and under it the step, the step count
/// and the clock. Tapping it opens the plan and the steps over it; the line stays where it is and keeps the count and clock.
struct LiveLineView: View {
    let line: LiveLine
    let started: Date?
    let frozenAt: Date?
    let expanded: Bool
    var canExpand = true
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Opened from the page the session started on, the line that page showed: shown first, so the first step comes in
    /// over it as a step does.
    @Environment(\.liveLineHandOver) private var handOver
    /// The step on screen, which a newer one replaces only once it has been readable for a moment.
    @State private var shown: LiveLine?
    @State private var shownAt = Date.distantPast
    @State private var shownOpen = false
    /// The step whose words last slid in: what a tap opened or closed changes in place.
    @State private var slid: LiveLine?

    private static let dwell: TimeInterval = 0.8

    /// Opened or closed and not yet shown: the line reads what the tap made of it straight away, so the step it named isn't
    /// on screen twice, as a row and as the line, while the steps open.
    private var tapped: Bool { shown != nil && shownOpen != expanded }
    private var current: LiveLine { tapped ? line : shown ?? handOver?.line ?? line }
    private var lastSlid: LiveLine { slid ?? current }
    private var moving: Bool { current.tone == .working && frozenAt == nil }
    /// Large text gives the step a second line rather than cutting it to its verb.
    private var roomy: Bool { typeSize >= .xLarge }

    var body: some View {
        Group {
            if canExpand {
                Button(action: toggle) { content }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityText)
                    .accessibilityValue(expanded ? "expanded" : "collapsed")
                    .accessibilityHint(expanded ? "Hides steps" : current.plan != nil ? "Shows the plan and steps" : "Shows steps")
            } else {
                content
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityText)
            }
        }
        .accessibilityAddTraits(.updatesFrequently)
        .animation(Motion.snappy(reduceMotion), value: slid?.key)
        .animation(Motion.snappy(reduceMotion), value: slid?.headline)
        .task(id: line) { await show(line) }
    }

    private var content: some View {
        HStack(spacing: Space.s) {
            Group {
                // A session the computer hasn't listed has no step yet to show; it spins where its first one will be.
                if current.key == LiveLine.starting, moving {
                    // The label's grey, as the line's other symbols: the accent spinner was faint on white.
                    ProgressView().controlSize(.small).tint(Color(.secondaryLabel))
                } else {
                    glyph(current.icon)
                        .font(.subheadline)
                        .foregroundStyle(tint ?? AnyShapeStyle(.secondary))
                }
            }
            // A step's glyph gives way to the next in place; a tap's change shows at once, as the words beside it do.
            .swaps(on: current.key == LiveLine.starting && moving ? nil : current.icon, animated: current.key == lastSlid.key)
            .frame(width: 22)
            .transaction(value: expanded) { $0.animation = nil }
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    swapping(lastSlid.headline ?? lastSlid.key) {
                        Shimmer(active: moving && !reduceMotion) { headline }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let plan = current.plan {
                        Text("\(plan.step) of \(plan.total)")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .contentTransition(.numericText(value: Double(plan.step)))
                    }
                }
                detail
            }
            // In place, in the tap's own moment: carried by the steps' motion, the words were revealed a letter at a time as
            // their room grew.
            .transaction(value: expanded) { $0.animation = nil }
            if canExpand {
                // Turns down toward the steps it opened, as a finished turn's line does.
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
        }
        .padding(.vertical, Space.xxs)
        .frame(minHeight: 44)
        .contentShape(.rect)
    }

    /// A new step rises a few points into place as the last one rises out, both fading; with Reduce Motion they cross-fade.
    /// The words pass over the line's place, which the two of them take while they pass, rather than in it: laid out, sliding
    /// words moved the line's baseline and stood it a row taller while they passed, and the page under it jumped. Nothing
    /// clips them: a full-height push needed a clip, which cut the descenders of the words coming in.
    private func swapping(_ key: String, @ViewBuilder _ content: () -> some View) -> some View {
        let words = content().contentTransition(.identity)
        return ZStack(alignment: .leading) { words.id(key).transition(.opacity) }
            .hidden()
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    words
                        .id(key)
                        .transition(reduceMotion ? .opacity : Self.rise)
                }
            }
    }

    private static let rise = AnyTransition.asymmetric(insertion: .opacity.combined(with: .offset(y: 6)),
                                                      removal: .opacity.combined(with: .offset(y: -6)))

    @ViewBuilder private func glyph(_ icon: LiveLine.Icon) -> some View {
        switch icon {
        case .symbol(let name): Image(systemName: name)
        case .agent(let agent): AgentMark(agent)
        }
    }

    @ViewBuilder private var headline: some View {
        if let words = current.headline {
            Text(words)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(current.hold != nil ? AnyShapeStyle(Color.amberText) : AnyShapeStyle(.secondary))
                .lineLimit(roomy ? 2 : 1)
        } else {
            phrase(.subheadline)
                .lineLimit(roomy ? 2 : 1)
                // A command's useful end is often its last word: the test it filters, the file it builds.
                .truncationMode(.middle)
        }
    }

    private func phrase(_ font: Font) -> Text {
        let verb = Text(current.verb).font(font.weight(.medium))
            .foregroundStyle(current.tone == .failed ? AnyShapeStyle(Color.destructive) : AnyShapeStyle(.secondary))
        guard let target = current.target else { return verb }
        let object = Text(target).font(current.mono ? font.monospaced() : font).foregroundStyle(.secondary)
        // The space between takes the font too: in the body's, it stood the line taller than a verb alone.
        return Text("\(verb) \(object)").font(font)
    }

    /// Under the lead: the step when the lead is the plan or a hold, then the step count and the clock. With large text the
    /// step takes a line of its own, so it isn't cut down to its verb.
    @ViewBuilder private var detail: some View {
        let lead = current.headline != nil
        let steps = current.steps > 0
        if lead && roomy {
            swapping(lastSlid.key) { phrase(.footnote).lineLimit(2).truncationMode(.middle) }
            if steps || started != nil { meta(steps: steps) }
        } else if lead || steps || started != nil {
            HStack(spacing: 0) {
                if lead {
                    swapping(lastSlid.key) { phrase(.footnote).lineLimit(1).truncationMode(.middle) }
                    if steps || started != nil { Text(" · ").fixedSize() }
                }
                meta(steps: steps)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    private func meta(steps: Bool) -> some View {
        HStack(spacing: 0) {
            if steps {
                Text(LiveLine.steps(current.steps)).monospacedDigit().fixedSize()
                if started != nil { Text(" · ").fixedSize() }
            }
            clock
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var clock: some View {
        if let started, frozenAt == nil {
            // The one clock on the page: only this text redraws each second.
            TimelineView(.periodic(from: started, by: 1)) { context in
                clockText(context.date.timeIntervalSince(started))
            }
        } else if let started, let frozenAt {
            clockText(frozenAt.timeIntervalSince(started))
        }
    }

    private func clockText(_ elapsed: TimeInterval) -> some View {
        ZStack(alignment: .leading) {
            Text(LiveLine.clockRoom(elapsed)).hidden()
            Text(LiveLine.clock(elapsed))
        }
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
    }

    private var tint: AnyShapeStyle? {
        switch current.tone {
        case .failed: AnyShapeStyle(Color.destructive)
        case .waiting: AnyShapeStyle(Color.amberText)
        case .working, .held: nil
        }
    }

    private var accessibilityText: String {
        let step = [current.verb, current.target].compactMap { $0 }.joined(separator: " ")
        let plan = current.plan.map { "plan step \($0.step) of \($0.total)" }
        let clock = started.map { LiveLine.clock((frozenAt ?? .now).timeIntervalSince($0)) }
        return [current.headline, plan, step, current.steps > 0 ? LiveLine.steps(current.steps) : nil, clock]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func show(_ next: LiveLine) async {
        let tapped = self.tapped
        let was = shown ?? handOver?.line
        let changed = was?.key != next.key || was?.headline != next.headline
        // A step's own words wait until the last ones have been readable a moment; what a tap opened or closed reads at once.
        if shown != nil, changed, !tapped {
            let wait = Self.dwell - Date.now.timeIntervalSince(shownAt)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
        }
        if changed {
            shownAt = .now
            if !tapped { slid = next }
        }
        shown = next
        shownOpen = expanded
        handOver?.taken()
    }
}

struct Shimmer<Content: View>: View {
    let active: Bool
    @ViewBuilder var content: Content
    @State private var crossed = false

    var body: some View {
        content
            .overlay {
                if active {
                    GeometryReader { proxy in
                        LinearGradient(colors: [.clear, Color(.label).opacity(0.7), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: proxy.size.width * 0.6)
                            .offset(x: crossed ? proxy.size.width : -proxy.size.width * 0.6)
                    }
                    .mask { content }
                    .allowsHitTesting(false)
                    .onAppear { withAnimation(Motion.shimmer) { crossed = true } }
                }
            }
    }
}
