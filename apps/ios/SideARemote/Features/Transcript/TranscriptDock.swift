import SideAProtocol
import SwiftUI

/// The one slot over the composer: an approval, else a question, else what the hosted session shows that needs a look.
struct TranscriptDock: View {
    let item: DockItem
    @Binding var typed: String
    /// The page's height: a long question scrolls inside part of it, so the conversation above stays in view.
    let room: CGFloat
    let focusComposer: () -> Void
    @State private var questionHeight: CGFloat?
    @State private var more = false
    @State private var scroll = ScrollPosition(edge: .top)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch item {
        case .approval(let request):
            ApprovalCard(request: request)
        case .question(let request):
            let cap = max(room * 0.5, 200)
            ScrollView {
                QuestionCard(request: request, typed: $typed, focusComposer: focusComposer)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { questionHeight = $0 }
            }
            .scrollPosition($scroll)
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height < geometry.contentSize.height - 8
            } action: { _, below in
                withAnimation(Motion.snappy(reduceMotion)) { more = below }
            }
            // Cut off, the card fades into its edge and says there is more, so the last options aren't taken for missing.
            .mask {
                VStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .black.opacity(more ? 0 : 1)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 56)
                }
            }
            .overlay(alignment: .bottom) {
                if more {
                    Button {
                        withAnimation(Motion.smooth(reduceMotion)) { scroll.scrollTo(edge: .bottom) }
                    } label: {
                        Label("More", systemImage: "chevron.down")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, Space.s)
                            .frame(minHeight: 30)
                            .hitArea(vertical: 7)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .padding(.bottom, Space.xs)
                    .transition(.opacity)
                    .accessibilityLabel("More options")
                    .accessibilityHint("Scrolls to the rest of the question")
                }
            }
            .clipShape(.rect(cornerRadius: Radius.questionCard, style: .continuous))
            // Its own height until that passes the cap; only then does it scroll.
            .frame(height: min(questionHeight ?? cap, cap))
        case .attention(let attention):
            AttentionCard(attention: attention)
        }
    }
}
