import SideAProtocol
import SideARemoteShared
import SwiftUI

/// The last few turns said, in a region of their own under the orb: the voice's on the left in white, yours on the right
/// and quieter, the newest brightest and nearest the controls. A turn grows in place as it is spoken. Only whole turns
/// show: the newest on as many lines as it takes and as many before it as fit. One that no longer fits fades out whole
/// as the rest move up; when even the newest doesn't fit, none show. A new turn rises in through a soft bottom edge.
struct CallCaptions: View {
    let lines: [CallCaption]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Each turn's height at this width, as laid out.
    @State private var heights: [CallCaption.ID: CGFloat] = [:]
    /// The region's height.
    @State private var room: CGFloat = 0

    /// The soft band at the top, a line tall, which no turn rests in, and the one at the bottom a new turn rises through.
    /// They are for turns on the move, so they don't grow with the text; with large text a line is far taller than the
    /// band, and every point goes to the words.
    static func fade(_ size: DynamicTypeSize) -> CGFloat { size.isAccessibilitySize ? 26 : 34 }
    static let foot: CGFloat = 14

    var body: some View {
        let shown = shown
        let fade = Self.fade(typeSize)
        CallCaptionColumn(spacing: Space.m, top: fade, foot: Self.foot) {
            ForEach(lines) { line in
                CallCaptionLine(line: line, latest: line.id == lines.last?.id)
                    .opacity(shown.contains(line.id) ? 1 : 0)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights[line.id] = $0 }
                    // A new turn comes up from under the region while the turns above move up by as much; the oldest,
                    // once the call lets it go, leaves upward faster than they follow. So no two ever cross.
                    .transition(reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                                                       removal: .offset(y: -240).combined(with: .opacity)))
            }
        }
        // Only a new turn, or one going, moves the others smoothly; one growing as it is spoken moves them at once.
        .animation(Motion.smooth(reduceMotion), value: lines.map(\.id))
        .animation(Motion.smooth(reduceMotion), value: shown)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { room = $0 }
        .onChange(of: lines.map(\.id)) { _, ids in heights = heights.filter { ids.contains($0.key) } }
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom).frame(height: fade)
                Color.black
                LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom).frame(height: Self.foot)
            }
        }
    }

    /// The turns that fit whole between the bands, newest first; one not yet measured shows once it is, and doesn't
    /// hold back those before it meanwhile.
    private var shown: Set<CallCaption.ID> {
        var left = room - Self.fade(typeSize) - Self.foot
        var shown = Set<CallCaption.ID>()
        for line in lines.reversed() {
            guard let height = heights[line.id] else { continue }
            guard height <= left + 0.5 else { break }
            shown.insert(line.id)
            left -= height + Space.m
        }
        return shown
    }
}

/// Turns stacked up from the newest at the bottom, each at its whole height, above a band at the bottom; whatever goes
/// above the region is out of sight. Asked its own height, it is the newest turn's with the bands: all it needs.
struct CallCaptionColumn: Layout {
    var spacing: CGFloat
    var top: CGFloat
    var foot: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        if let height = proposal.height { return CGSize(width: width, height: height) }
        let newest = subviews.last?.sizeThatFits(ProposedViewSize(width: width, height: nil)).height ?? 0
        return CGSize(width: width, height: newest > 0 ? top + newest + foot : 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var bottom = bounds.maxY - foot
        for subview in subviews.reversed() {
            // At its own height and no proposed one, which can round a whole turn into a cut line.
            let unbounded = ProposedViewSize(width: bounds.width, height: nil)
            let height = subview.sizeThatFits(unbounded).height
            subview.place(at: CGPoint(x: bounds.minX, y: bottom - height), anchor: .topLeading, proposal: unbounded)
            bottom -= height + spacing
        }
    }
}

/// One turn said. Who said it is in where it sits and how it looks, so no name sits over every turn.
struct CallCaptionLine: View {
    let line: CallCaption
    let latest: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        let you = line.speaker == .you
        // The voice's turns a size up, except where all text is large already and a turn needs every line it can get.
        CallCaptionText(text: line.text, style: you || typeSize.isAccessibilitySize ? .body : .title3, weight: you ? .regular : .medium,
                        alignment: you == (direction == .leftToRight) ? .right : .left)
            .opacity(you ? (latest ? 0.72 : 0.52) : (latest ? 1 : 0.56))
            .frame(maxWidth: .infinity, alignment: you ? .trailing : .leading)
            // Set in from the other side, so whose turn it is shows; less so with large text, which needs the width.
            .padding(you ? .leading : .trailing, typeSize.isAccessibilitySize ? Space.l : Space.xl * 2)
            .animation(.easeOut(duration: 0.2), value: latest)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(you ? "You: \(line.text)" : "Side A: \(line.text)")
    }
}

/// Under Reduce Motion, the sign the call hears you: five bars, tallest in the middle, as high as your voice is loud,
/// changing in place, and gone while you're quiet.
struct CallLevelBars: View {
    /// Your voice's level.
    let level: Float

    private static let shape: [CGFloat] = [0.45, 0.75, 1, 0.75, 0.45]

    var body: some View {
        let loud = CGFloat(min(1, level * 1.4))
        HStack(spacing: 4) {
            ForEach(Self.shape.indices, id: \.self) { index in
                Capsule()
                    .fill(.white)
                    .frame(width: 5, height: 6 + 18 * loud * Self.shape[index])
            }
        }
        .frame(height: 26)
        .opacity(level >= CallLevels.speaking ? 1 : 0)
        .transaction { $0.animation = nil }
        .accessibilityHidden(true)
    }
}

/// The agent's question, which is answered in the session: Answer puts the call behind the pill to show it.
struct CallQuestionCard: View {
    let question: String
    let agent: AgentProvider
    let answer: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            CallCardText {
                VStack(alignment: .leading, spacing: Space.s) {
                    Label("\(agent.title) asks", systemImage: "questionmark.bubble")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(question)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .privacySensitive()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            CallCardButton(title: "Answer", prominent: true, action: answer)
                .accessibilityHint("Opens the session. The call goes on.")
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: ApprovalCard.radius, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// What the session waits on, as the transcript draws it: the same card and answers, on the call's dark screen.
struct CallRequestCard: View {
    let request: RemoteRequest
    let review: () -> Void

    var body: some View {
        ApprovalCard(request: request, style: .call, review: review)
    }
}

/// What the voice handed to the agent, in the exact words that went, and what became of them. Sent hands-free; one the
/// reply route wants Face ID for waits here for Send.
struct CallHandoffCard: View {
    let call: CallModel
    let handoff: CallHandoff
    let state: CallHandoff.State
    let agent: AgentProvider
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            CallCardText {
                VStack(alignment: .leading, spacing: Space.s) {
                    // One state for the next in place and at once, symbol and words as one text: a symbol of its own
                    // slides the old one down through the words under it as it's replaced; cross-faded words sit on
                    // top of each other.
                    Text("\(Image(systemName: line.symbol)) \(line.text)")
                        .contentTransition(.identity)
                        .accessibilityLabel(line.text)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(line.failed ? AnyShapeStyle(Color.destructive) : AnyShapeStyle(.secondary))
                    Text(handoff.proposal.text)
                        .font(.body)
                        .foregroundStyle(state == .takenBack ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                        .fixedSize(horizontal: false, vertical: true)
                        .privacySensitive()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            buttons
                // A button the card grows to hold shows once the card has grown and settled where it rests: shown at
                // once, it rides below the card's foot, over the controls, while the card moves up to make its room.
                .transition(reduceMotion ? .opacity : .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.3)),
                                                                   removal: .opacity.animation(.easeOut(duration: 0.12))))
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: ApprovalCard.radius, style: .continuous))
        .accessibilityElement(children: .contain)
        .sensoryFeedback(.error, trigger: call.takeBackFailures)
    }

    @ViewBuilder private var buttons: some View {
        switch state {
        case .proposed where handoff.asks && call.state.isLive:
            HStack(spacing: DecisionSize.regular.gap) {
                CallCardButton(title: "Discard", prominent: false) { call.discard() }
                CallCardButton(title: "Send", symbol: Biometry.current.symbol, prominent: true) { call.send() }
                    .accessibilityHint("Asks for \(Biometry.current.phrase), then sends these words to \(agent.title)")
            }
        case .queued where call.canTakeBack:
            CallCardButton(title: "Take Back", prominent: false) { call.takeBack() }
                .accessibilityHint("\(agent.title) won't get it")
        case .failed where call.canRetry:
            CallCardButton(title: "Retry", prominent: false) { call.retry() }
                .accessibilityHint("Sends these words to \(agent.title) again")
        default:
            EmptyView()
        }
    }

    private var line: (text: String, symbol: String, failed: Bool) {
        switch state {
        case .proposed:
            let when = CallHandoff.when(call.sends)
            return ("For \(agent.title) · \(when.title)", when.symbol, false)
        case .sending: return ("Sending…", "arrow.up", false)
        case .queued: return ("Queued for \(agent.title)", "text.append", false)
        case .sent: return ("Sent", "paperplane", false)
        case .read: return ("Read by \(agent.title)", "checkmark", false)
        case .takingBack: return ("Taking back…", "arrow.uturn.backward", false)
        case .takenBack: return ("Taken back", "arrow.uturn.backward", false)
        case .discarded: return ("Discarded", "xmark", false)
        case .failed(let reason): return (reason.isEmpty ? "Not sent" : "Not sent · \(reason)", "exclamationmark.circle.fill", true)
        }
    }
}

/// A card's words, whole where they fit. In less room they scroll, from their top, and the answers under them stay in
/// view: what's asked and how to answer it always show.
///
/// One scroll view that only scrolls, and fades at its foot, once its words are taller than its room by more than a
/// rounding: picking between the words and a scrolling copy of them by whether they fit sent words that fit to the copy,
/// faded, when the room came out a fraction short. Whether it's cut changes only how it's drawn, never its size, so it
/// can't jolt the screen while a card is still coming in.
struct CallCardText<Content: View>: View {
    /// Told whether the words run past the room, so not all of them show at once.
    var overflows: Binding<Bool>?
    @ViewBuilder var content: Content
    @State private var cut = false
    @State private var atEnd = true

    private static var fade: CGFloat { 20 }

    var body: some View {
        // Its ideal height is its words', so the card is as tall as they are until it's given less.
        ScrollView { content }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(cut ? .visible : .hidden)
            // A cut line fades out, reading as more to come, until the last line is scrolled up into view.
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(cut && !atEnd ? 0 : 1)], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fade)
                }
            }
            .onScrollGeometryChange(for: [Bool].self) { geometry in
                [geometry.contentSize.height > geometry.containerSize.height + 1,
                 geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 1]
            } action: { _, now in
                cut = now[0]
                atEnd = now[1]
                overflows?.wrappedValue = now[0]
            }
    }
}

/// A decision's button on a call, as every approval draws it: quiet grey, or amber with a dark label.
struct CallCardButton: View {
    let title: String
    var symbol: String?
    let prominent: Bool
    let action: () -> Void

    var body: some View {
        let button = Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
            }
        }
        if prominent {
            button.buttonStyle(AmberDecisionStyle())
        } else {
            button.buttonStyle(QuietDecisionStyle())
        }
    }
}
