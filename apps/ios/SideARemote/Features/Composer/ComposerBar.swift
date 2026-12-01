import SideAProtocol
import SwiftUI

/// The row along a composer's foot: + and the model chip on the leading edge, the mic and the round button on the
/// trailing one. A session's composer and New Session draw the same row, so the bar a session starts from is the bar it
/// is answered with. While a dictation runs, its controls take the row, each where the bar's own was: swapped at once, in
/// the same update as the words going into the field, so the two rows are never seen together.
struct ComposerBar<Leading: View, Trailing: View>: View {
    var dictation: Dictation?
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let dictating = dictation?.isActive == true
        ZStack {
            if let dictation, dictating {
                DictationControls(dictation: dictation)
            } else {
                HStack(spacing: Space.xxs) {
                    leading
                    Spacer(minLength: 0)
                    trailing
                        .keepsGlowShort()
                }
                // One row at every size: past this the model chip outgrew the card. The field above keeps the reader's size.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            }
        }
        .transaction(value: dictating) { $0.animation = nil }
        .padding(.horizontal, 2)
        .padding(.bottom, 2)
    }
}

/// The round button at the composer's trailing edge: Send, Stop, Save or Start.
struct ComposerRound<Fill: ShapeStyle>: View {
    let symbol: String
    var size: CGFloat = 15
    var weight: Font.Weight = .semibold
    let foreground: AnyShapeStyle
    let fill: Fill

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: weight))
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(foreground)
            .frame(width: 36, height: 36)
            .background {
                Circle().fill(fill)
            }
            // Glass renders what's on it vibrant; the send circle stays solid.
            .compositingGroup()
            .hitArea(horizontal: 4, vertical: 4)
            .hoverEffect(.highlight)
    }
}

/// The mic beside the round button, whatever the field holds.
struct ComposerMic: View {
    let dictation: Dictation
    @State private var microphone = Microphone.shared

    var body: some View {
        Button("Dictate", systemImage: "mic") { Task { await dictation.begin() } }
            .labelStyle(.iconOnly)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
            .buttonStyle(.plain)
            .disabled(microphone.current == .call)
    }
}

/// The model chip's face: the model's short name, its effort's gauge and a chevron, or "⇄" alone while a handoff waits.
/// In the label's own colour: on glass the secondary one fell under 3:1 and read as a placeholder, not a control.
struct ModelChipLabel: View {
    /// Nil while a handoff waits for Send: the chip is only "⇄", so the field keeps its width.
    let title: String?
    let effort: Effort?

    var body: some View {
        HStack(spacing: 5) {
            if let title {
                Text(title)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            } else {
                Image(systemName: "arrow.left.arrow.right").font(.body.weight(.medium))
            }
            if title != nil, let effort {
                Image(systemName: effort.gauge)
                    .font(.footnote.weight(.semibold))
                    .contentTransition(.symbolEffect(.replace))
            }
            if title != nil {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.primary)
        .padding(.leading, Space.xxs)
        .padding(.trailing, Space.s)
        .frame(height: 44)
        .contentShape(.capsule)
        .hoverEffect(.highlight)
    }
}

enum ComposerCard {
    static let radius: CGFloat = 26
}

extension View {
    /// The glass a composer's field and bar sit on.
    func composerCard() -> some View {
        frame(minHeight: 48)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: ComposerCard.radius, style: .continuous))
    }
}

/// Pressed, or with its sheet up, the chip sits on a faint capsule.
struct ComposerChipStyle: ButtonStyle {
    let open: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.pressedBacking(configuration.isPressed || open, in: Capsule().inset(by: 4))
    }
}
