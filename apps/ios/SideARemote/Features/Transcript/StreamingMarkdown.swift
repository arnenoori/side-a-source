import SideASessionKit
import SwiftUI

struct StreamingMarkdown: View {
    let text: String
    let sourceID: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Int
    @State private var last: Date?
    @State private var reveals: [(start: Int, end: Int, at: Date)] = []
    @State private var now = Date.now

    static let minimumRate = 45.0
    static let maximumLag = 0.4
    static let fade = 0.12

    init(_ text: String, sourceID: String, startEmpty: Bool = false) {
        self.text = text
        self.sourceID = sourceID
        _shown = State(initialValue: startEmpty ? 0 : text.count)
    }

    private var catchingUp: Bool { !reduceMotion && shown < text.count }
    private var running: Bool { catchingUp || !reveals.isEmpty }

    var body: some View {
        let visible = String(text.prefix(reduceMotion ? text.count : shown))
        let split = StreamingText.frozenEnd(of: visible)
        VStack(alignment: .leading, spacing: Space.s) {
            if split > 0 {
                FrozenMarkdown(text: String(visible.prefix(split)), sourceID: sourceID).equatable()
            }
            MarkdownView(String(visible.dropFirst(split)), sourceID: "\(sourceID)-tail", fading: fading(upTo: visible.count))
        }
        .modifier(Growing())
        .background {
            if running {
                TimelineView(.animation) { context in
                    Color.clear.onChange(of: context.date, initial: true) { _, now in advance(to: now) }
                }
            }
        }
        .onChange(of: catchingUp) { _, running in if !running { last = nil } }
        .onChange(of: text.count) { _, count in
            if shown > count { shown = count; reveals.removeAll() }
        }
    }

    private func fading(upTo end: Int) -> [FadingWords] {
        reveals.map { reveal in
            FadingWords(count: max(0, min(reveal.end, end) - min(reveal.start, end)),
                        opacity: min(1, max(0, now.timeIntervalSince(reveal.at) / Self.fade)))
        }
    }

    private func advance(to now: Date) {
        self.now = now
        reveals.removeAll { now.timeIntervalSince($0.at) >= Self.fade }
        defer { last = now }
        guard catchingUp, let last else { return }
        let backlog = text.count - shown
        let rate = max(Self.minimumRate, Double(backlog) / Self.maximumLag)
        let target = min(text.count, shown + max(1, Int((rate * now.timeIntervalSince(last)).rounded())))
        let next = StreamingText.wordBoundary(in: text, atOrAfter: target)
        if next > shown {
            reveals.append((shown, next, now))
            shown = next
        }
    }
}

private struct FrozenMarkdown: View, Equatable {
    let text: String
    let sourceID: String

    var body: some View { MarkdownView(text, sourceID: sourceID) }
}

/// Words that stream in grow their room over a moment rather than a line at a time: at the page's end the page went up by
/// a line in one frame each time one began.
private struct Growing: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var height: CGFloat?

    func body(content: Content) -> some View {
        GrowLayout(height: height) {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { natural in
                if let height, natural > height, !reduceMotion {
                    withAnimation(.smooth(duration: 0.25)) { self.height = natural }
                } else {
                    height = natural
                }
            }
        }
        .clipped()
    }
}

/// Lays its content out whole and shows `height` of it from the top, no more than all of it, frame by frame as `height`
/// moves.
private struct GrowLayout: Layout {
    var height: CGFloat?

    var animatableData: CGFloat {
        get { height ?? 0 }
        set { height = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let size = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: height.map { min($0, size.height) } ?? size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let size = content.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        content.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }
}
