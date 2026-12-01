import SwiftUI

extension View {
    /// Shown, or folded away to no height where it stands. The rows stay laid out while folded, so they open by their own
    /// height, which the page measures frame by frame: at its end it keeps its end as they open, and elsewhere it can keep the
    /// line that opened them still. Rows put in as a fold opened were measured once more partway, and the page jumped.
    func unfolded(_ shown: Bool, from edge: VerticalEdge) -> some View {
        modifier(Unfolding(amount: shown ? 1 : 0, edge: edge))
    }
}

extension AnyTransition {
    /// Comes and goes by its height, as `unfolded` does.
    static func unfold(from edge: VerticalEdge) -> AnyTransition {
        .modifier(active: Unfolding(amount: 0, edge: edge), identity: Unfolding(amount: 1, edge: edge))
    }
}

struct Unfolding: ViewModifier {
    let amount: CGFloat
    /// The edge the rows stay against while the rest of them opens: the line under rows that open above it.
    let edge: VerticalEdge

    func body(content: Content) -> some View {
        UnfoldLayout(amount: amount, edge: edge) { content }
            .clipped()
            .opacity(amount)
            .accessibilityHidden(amount == 0)
            .allowsHitTesting(amount == 1)
    }
}

private struct UnfoldLayout: Layout {
    var amount: CGFloat
    let edge: VerticalEdge

    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let size = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: size.height * amount)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let size = content.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        let top = edge == .top ? bounds.minY : bounds.maxY - size.height
        content.place(at: CGPoint(x: bounds.minX, y: top), proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }
}
