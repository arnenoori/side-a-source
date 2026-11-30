import SwiftUI

/// What's too tall for its room: it scrolls, fading out at the bottom until the end shows, so a cut line reads as more
/// to come. Show All hands it the whole sheet. `reachedEnd`: its end has been on screen.
struct OverflowScroll<Content: View>: View {
    let showsAll: Bool
    let showAll: () -> Void
    var reachedEnd: () -> Void = {}
    @ViewBuilder var content: Content
    @State private var atEnd = false

    var body: some View {
        VStack(alignment: .trailing, spacing: Space.xxs) {
            ScrollView { content }
                .scrollBounceBehavior(.basedOnSize)
                .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.maxY >= $0.contentSize.height - 1 } action: { _, end in
                    atEnd = end
                    if end { reachedEnd() }
                }
                .mask {
                    VStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [.black, .black.opacity(atEnd ? 1 : 0)], startPoint: .top, endPoint: .bottom)
                            .frame(height: 44)
                    }
                }
            if !showsAll {
                Button("Show All", action: showAll)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless)
                    .frame(minHeight: 32)
                    .hitArea(horizontal: Space.xs)
            }
        }
    }
}
