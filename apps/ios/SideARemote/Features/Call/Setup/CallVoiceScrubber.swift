import SideAProtocol
import SwiftUI
import UIKit

/// Where each voice sits on the scrubber: all of them across its width at once, in the pages' order, a small gap between
/// languages, so where the page is among them shows at a glance.
struct CallVoiceScrubberLayout: Equatable {
    /// Each voice's centre, from the leading edge.
    let centres: [CGFloat]
    /// A gap between languages, as a share of the space each voice has.
    static let gap: CGFloat = 0.9

    init(_ voices: [CallVoice], width: CGFloat) {
        let breaks = voices.indices.dropFirst().filter { CallVoiceLook.language(voices[$0]) != CallVoiceLook.language(voices[$0 - 1]) }.count
        let pitch = width / max(CGFloat(voices.count) + Self.gap * CGFloat(breaks), 1)
        var centres: [CGFloat] = []
        var leading: CGFloat = 0
        for index in voices.indices {
            if index > 0, CallVoiceLook.language(voices[index]) != CallVoiceLook.language(voices[index - 1]) { leading += pitch * Self.gap }
            centres.append(leading + pitch / 2)
            leading += pitch
        }
        self.centres = centres
    }

    /// The voice under `x`: the nearest, so a finger in a gap still has one.
    func index(at x: CGFloat) -> Int? {
        centres.indices.min { abs(centres[$0] - x) < abs(centres[$1] - x) }
    }

    func centre(_ index: Int) -> CGFloat { centres.indices.contains(index) ? centres[index] : 0 }
}

/// The voices as one scrubber, every one in its colour across the width, grouped by language: the page shown wears a
/// ringed thumb, the Mac's voice a caret under it. A touch anywhere on its 44 points picks the voice under the finger and
/// a drag moves through them, the thumb staying on the voice under the finger, a bubble above naming it and a tick for
/// each voice passed; the pages change once, when the finger lifts.
struct CallVoiceScrubber: View {
    let voices: [CallVoice]
    let chosen: String?
    /// The page shown.
    let index: Int
    /// A drag began or ended; ended, with the voice it ended on.
    var scrubbing: (Bool) -> Void
    var pick: (Int) -> Void
    @State private var scrub = CallVoiceScrub()
    /// Back to false however the touch ends: `onEnded` doesn't run for one the system cancels.
    @GestureState private var touching = false
    @State private var bubble = CGSize.zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var hovered: Int? { scrub.hovered }
    private var picked: Int? { scrub.picked }
    private var dragged: Bool { scrub.dragged }

    static let height: CGFloat = 44
    private static let thumb: CGFloat = 20

    var body: some View {
        GeometryReader { geometry in
            let layout = CallVoiceScrubberLayout(voices, width: geometry.size.width)
            let shown = hovered ?? picked ?? index
            ZStack(alignment: .topLeading) {
                ForEach(Array(voices.enumerated()), id: \.element.id) { offset, voice in
                    Capsule()
                        .fill(Color(uiColor: CallVoiceLook.light(voice.name)))
                        .frame(width: 3.5, height: 14)
                        .position(x: layout.centre(offset), y: Self.height / 2)
                    if voice.name == chosen {
                        CaretUp()
                            .fill(.white)
                            .frame(width: 8, height: 5)
                            .position(x: layout.centre(offset), y: Self.height / 2 + Self.thumb / 2 + 6)
                    }
                }
                thumb(voices.indices.contains(shown) ? voices[shown] : nil)
                    .position(x: layout.centre(shown), y: Self.height / 2)
                    // On the voice under the finger as it moves; eased only when the pages move it.
                    .animation(hovered != nil || reduceMotion ? nil : Motion.snappy(false), value: shown)
            }
            .frame(width: geometry.size.width, height: Self.height, alignment: .topLeading)
            // Above the strip without taking room from it.
            .overlay(alignment: .topLeading) {
                if dragged, let hovered, voices.indices.contains(hovered) {
                    CallVoiceBubble(voice: voices[hovered], chosen: voices[hovered].name == chosen)
                        .fixedSize()
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { bubble = $0 }
                        // Centred over the finger, kept inside the strip's width, and clear above it.
                        .offset(x: min(max(layout.centre(hovered) - bubble.width / 2, 0), max(geometry.size.width - bubble.width, 0)),
                                y: -bubble.height - Space.xxs)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(.rect)
            .gesture(drag(layout))
            .animation(Motion.snappy(reduceMotion), value: dragged)
        }
        .frame(height: Self.height)
        .onChange(of: index) { scrub.picked = nil }
        .onChange(of: touching) { _, touching in if !touching { cancel() } }
        .onChange(of: scenePhase) { if $1 != .active { cancel() } }
        .onDisappear { cancel() }
        .sensoryFeedback(.selection, trigger: hovered) { old, new in old != nil && new != nil }
    }

    private func cancel() {
        if scrub.cancel() { scrubbing(false) }
    }

    private func thumb(_ voice: CallVoice?) -> some View {
        Circle()
            .fill(Color(uiColor: voice.map { CallVoiceLook.light($0.name) } ?? .white))
            .overlay { Circle().strokeBorder(.white, lineWidth: 2.5) }
            .frame(width: Self.thumb, height: Self.thumb)
            .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
    }

    private func drag(_ layout: CallVoiceScrubberLayout) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($touching) { _, touching, _ in touching = true }
            .onChanged { value in
                if scrub.move(over: layout.index(at: value.location.x), by: value.translation.width) { scrubbing(true) }
            }
            .onEnded { value in
                let target = scrub.lift(over: layout.index(at: value.location.x), page: index)
                scrubbing(false)
                if let target { pick(target) }
            }
    }
}

/// A touch on the scrubber: the voice under the finger, whether it has moved far enough to be a drag rather than a tap
/// (a tap shows no bubble), and where the last one lifted.
struct CallVoiceScrub: Equatable {
    private(set) var hovered: Int?
    private(set) var dragged = false
    /// Where the finger lifted, held until the pages get there, so the thumb doesn't spring back meanwhile.
    var picked: Int?

    /// True for the touch's first move, which starts the scrub.
    mutating func move(over voice: Int?, by translation: CGFloat) -> Bool {
        let starts = hovered == nil
        hovered = voice
        if abs(translation) > 6 { dragged = true }
        return starts
    }

    /// The voice the finger lifted on, to pick.
    mutating func lift(over voice: Int?, page: Int) -> Int? {
        let target = voice ?? hovered
        picked = target == page ? nil : target
        hovered = nil
        dragged = false
        return target
    }

    /// The touch went without lifting: the system took it, the app left, or the scrubber did. Nothing is picked; true
    /// when a scrub was under way, so it can be said over.
    mutating func cancel() -> Bool {
        defer {
            hovered = nil
            dragged = false
        }
        return hovered != nil
    }
}

/// The voice under the finger: its name, and its accent where that isn't the user's own, which names its language's group.
private struct CallVoiceBubble: View {
    let voice: CallVoice
    let chosen: Bool

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: Space.xxs) {
                Text(CallVoiceLook.name(voice)).font(.headline)
                if chosen { Image(systemName: "checkmark").font(.footnote.weight(.bold)) }
            }
            if let accent = CallVoiceLook.accent(voice) {
                Text(accent).font(.caption).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.xs)
        .glassEffect(.regular, in: .rect(cornerRadius: 14, style: .continuous))
    }
}

/// The mark under the Mac's voice.
nonisolated private struct CaretUp: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}
