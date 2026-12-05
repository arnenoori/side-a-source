import AppKit
import SideAProtocol
import SwiftUI

/// The only way the app draws an agent: Claude's spark, or for Codex OpenAI's Blossom, each exactly as published.
///
/// It takes the frame and baseline an SF Symbol takes in the font around it, so it sits where a symbol sat, lines up
/// with the words beside it, and both agents take the same room; `.font` and `.imageScale` size it as they would a
/// symbol. Its colours are the publishers' and ignore `foregroundStyle`: the spark is Clay everywhere, the Blossom black
/// in light surroundings and white in dark ones (set `.environment(\.colorScheme, .dark)` on a dark surface). Put it on
/// the surface's own background, never on a coloured tile. On a selection filled with the accent colour, where the system
/// turns a symbol white, the Blossom takes OpenAI's white file; the spark stays Clay, the only colour Anthropic publishes
/// it in. An agent this build doesn't know keeps the terminal symbol. A menu draws only images, which can't follow its
/// highlight, so menus name agents in words.
struct AgentMark: View {
    let agent: AgentProvider
    /// One mark gives way to the next with a short scale and fade; `swaps: false` changes at once, for a choice the
    /// person just made, whose words beside it change in the same frame.
    var swaps = true

    init(_ agent: AgentProvider, swaps: Bool = true) { self.agent = agent; self.swaps = swaps }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // SwiftUI gives a custom view no other way to size and align itself like a symbol in the font around it.
        Image(systemName: "asterisk").hidden()
            .overlay { ZStack { art.id(agent).transition(Self.swap) } }
            .animation(swaps ? Self.swapAnimation(reduceMotion) : nil, value: agent)
            .accessibilityElement()
            .accessibilityLabel(agent.title)
            .accessibilityAddTraits(.isImage)
    }

    @ViewBuilder private var art: some View {
        if let art = Self.art(agent, scheme: scheme, filled: prominence == .increased) { MarkShape(art: art) } else { Image(systemName: "terminal") }
    }

    /// The publisher's file for this agent on this background (`filled`: a selection's accent fill); none for an agent
    /// this build doesn't know, which gets nothing of Claude's or Codex's.
    static func art(_ agent: AgentProvider, scheme: ColorScheme, filled: Bool = false) -> AgentMarkArt? {
        switch agent {
        case .claude: .claude
        case .codex: scheme == .dark || filled ? .codexDark : .codexLight
        case .antigravity: scheme == .dark || filled ? .antigravityDark : .antigravityLight
        case .custom, .unknown: nil
        }
    }

    /// How a mark or a status glyph gives way to the next one in place: a short scale and fade, as the system replaces
    /// a symbol. The caller's frame stays put, so nothing beside it moves.
    static let swap = AnyTransition.opacity.combined(with: .scale(scale: 0.6))

    /// Under 200 ms and easing out; none under Reduce Motion, where the new glyph simply appears.
    static func swapAnimation(_ reduceMotion: Bool) -> Animation? { reduceMotion ? nil : .easeOut(duration: 0.16) }
}

extension View {
    /// Replaces this glyph with the next when `value` changes, with `AgentMark.swap`, inside whatever frame the caller
    /// gives it; at once when `animated` is false. For values that change a few times a minute (a status, an agent), not
    /// every frame.
    func swaps(on value: some Hashable, animated: Bool = true) -> some View { modifier(Swap(value: value, animated: animated)) }
}

private struct Swap<Value: Hashable>: ViewModifier {
    let value: Value
    let animated: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        ZStack { content.id(value).transition(AgentMark.swap) }
            .animation(animated ? AgentMark.swapAnimation(reduceMotion) : nil, value: value)
    }
}

private struct MarkShape: View {
    let art: AgentMarkArt

    var body: some View {
        if let drawing = art.drawing { MarkOutline(path: drawing.path, share: art.share).fill(drawing.color) }
    }
}

/// The unit-square outline, centred in the space given at `share` of its shorter side.
private struct MarkOutline: Shape {
    let path: Path
    let share: CGFloat

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height) * share
        return path.applying(CGAffineTransform(translationX: rect.midX - side / 2, y: rect.midY - side / 2).scaledBy(x: side, y: side))
    }
}
