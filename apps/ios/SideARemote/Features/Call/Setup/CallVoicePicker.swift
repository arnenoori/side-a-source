import SideAProtocol
import SideARemoteShared
import SwiftUI
import UIKit

/// Every voice, a page each: the call's orb in the voice's own colour, which glows into the whole screen, and its name.
/// A page that lands plays the voice saying one sentence and the orb moves with it; tapping the orb plays it again or
/// stops it, and a swipe stops it. A voice with no sample has the same page, dimmed, saying so where the sample's trouble
/// would be. Under the pages a scrubber holds every voice at once (`CallVoiceScrubber`); the page and its glow change once
/// when the finger lifts from it, never as it passes voices, and the glow crossfades rather than cutting. Each page
/// passed ticks, and the page landing taps. Dark, as the call it leads to is.
struct CallVoicePicker: View {
    let store: CallSetupStore
    let purpose: CallSetupPurpose
    let samples: VoiceSamples
    /// With the voice on screen: Start Call or Done. Throws what to show above the button.
    var finish: (String) async throws -> Void
    var close: () -> Void
    @State private var page: String?
    @State private var settles = 0
    /// The pages fade out and back in around a jump from the scrubber, rather than cutting.
    @State private var jumping = false
    @State private var working = false
    @State private var failure: String?
    @State private var shown = false
    /// The scrubber below is held: the sample waits for it to let go.
    @State private var scrubbing = false
    @FocusState private var focused: Bool
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase

    init(store: CallSetupStore, purpose: CallSetupPurpose, samples: VoiceSamples, finish: @escaping (String) async throws -> Void,
         close: @escaping () -> Void) {
        self.store = store; self.purpose = purpose; self.samples = samples; self.finish = finish; self.close = close
        _page = State(initialValue: store.settings.flatMap(CallVoicePick.opening))
    }

    private var voices: [CallVoice] { store.settings.map(CallVoicePick.pages) ?? [] }
    private var index: Int { voices.firstIndex { $0.name == page } ?? 0 }
    private var voice: CallVoice? { voices.indices.contains(index) ? voices[index] : nil }
    /// Samples play by themselves, except under VoiceOver, which would talk over them; its action still plays one.
    private var autoplay: Bool { !voiceOver && scenePhase == .active }

    var body: some View {
        VStack(spacing: Space.s) {
            pager
                .opacity(jumping ? 0 : 1)
            CallVoiceScrubber(voices: voices, chosen: store.settings?.voice, index: index, scrubbing: scrub, pick: jump)
                .frame(maxWidth: 520)
                .padding(.horizontal, Space.l)
                .accessibilityHidden(true)
        }
        .padding(.bottom, Space.xs)
        .safeAreaInset(edge: .bottom) { bottom }
        .background {
            CallVoiceGlow(voice: voice, samples: samples, still: reduceMotion).ignoresSafeArea()
        }
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark", action: close).tint(.primary)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            focused = true
            guard !shown, let voice else { return }
            shown = true
            samples.settled(on: voice, play: autoplay)
            samples.fetchAround(voices, at: index)
        }
        .onChange(of: scenePhase) { if $1 != .active { samples.stop() } }
        .onChange(of: page) { failure = nil }
        .sensoryFeedback(.selection, trigger: page)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.6), trigger: settles)
    }

    // MARK: Pages

    private var pager: some View {
        let still = reduceMotion
        let accent = accent.uiColor
        return ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(voices) { voice in
                    CallVoicePage(voice: voice, state: samples.state(voice), samples: samples, hueTurn: CallVoiceLook.turn(voice.name, from: accent),
                                  toggle: { toggle(voice) })
                        .containerRelativeFrame(.horizontal)
                        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                            content
                                .opacity(1 - 0.6 * abs(phase.value))
                                .scaleEffect(still ? 1 : 1 - 0.14 * abs(phase.value))
                        }
                        .id(voice.name)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $page)
        .scrollIndicators(.hidden)
        // The pages scroll sideways only: nothing passes under the bar for it to set off.
        .scrollEdgeEffectHidden(true, for: .top)
        .onScrollPhaseChange { _, phase in
            switch phase {
            case .idle: if !scrubbing { landed() }
            case .interacting, .tracking: samples.stop()
            default: break
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Voice")
        .accessibilityValue(spokenPage)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: go(to: index + 1)
            case .decrement: go(to: index - 1)
            @unknown default: break
            }
        }
        .accessibilityAction(named: samples.current == voice?.name ? "Stop Sample" : "Play Sample") { if let voice { toggle(voice) } }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.rightArrow) { go(to: index + 1); return .handled }
        .onKeyPress(.leftArrow) { go(to: index - 1); return .handled }
    }

    private var spokenPage: String {
        guard let voice else { return "" }
        let note: String? = switch samples.state(voice) {
        case .failed: "sample didn't load"
        case .unavailable: "no preview"
        default: nil
        }
        let chosen = voice.name == store.settings?.voice ? "current voice" : nil
        return [CallVoiceLook.name(voice), CallVoiceLook.accent(voice), chosen, note, "\(index + 1) of \(voices.count)"]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private func landed() {
        settles += 1
        guard let voice else { return }
        samples.settled(on: voice, play: autoplay)
        samples.fetchAround(voices, at: index)
    }

    private func scrub(_ held: Bool) {
        scrubbing = held
        if held { samples.stop() }
    }

    /// From the scrubber, once its finger lifts: the pages fade to the voice rather than scroll past every one between.
    private func jump(to target: Int) {
        guard voices.indices.contains(target) else { return }
        guard target != index else { return landed() }
        let name = voices[target].name
        withAnimation(.easeIn(duration: 0.08)) { jumping = true } completion: {
            // Without an animation, so the pages don't scroll past every voice between; the glow's own crossfade still runs.
            page = name
            withAnimation(.easeOut(duration: 0.18)) { jumping = false }
            landed()
        }
    }

    private func go(to target: Int) {
        guard voices.indices.contains(target) else { return }
        samples.stop()
        withAnimation(Motion.settle(reduceMotion)) { page = voices[target].name }
        // A jump with no scrolling has no phase to land in.
        if reduceMotion || voiceOver {
            settles += 1
            samples.settled(on: voices[target], play: autoplay)
            samples.fetchAround(voices, at: target)
        }
    }

    private func toggle(_ voice: CallVoice) {
        if samples.current == voice.name { samples.stop() } else { Task { await samples.play(voice, ask: retrying(voice) ? .retry : .make) } }
    }

    /// Retry after a failure asks the Mac to try again a voice whose sample failed within the hour.
    private func retrying(_ voice: CallVoice) -> Bool { samples.state(voice) == .failed }

    // MARK: Done

    private var bottom: some View {
        CallSetupDoneBar(title: purpose.calls ? "Start Call" : "Done", working: working, failure: failure, disabled: voice == nil,
                         hint: voice.map { "Calls with \(CallVoiceLook.name($0))" }) { done() }
    }

    private func done() {
        guard let voice, !working else { return }
        samples.stop()
        working = true
        failure = nil
        Task {
            do {
                try await finish(voice.name)
            } catch {
                failure = CallSetupFlow.message(error)
            }
            working = false
        }
    }
}

/// The voice's colour glowing into the black. It changes as the page does, crossfading over a third of a second, never
/// frame by frame; around the orb it brightens with the sample's loudness, except under Reduce Motion.
private struct CallVoiceGlow: View {
    let voice: CallVoice?
    let samples: VoiceSamples
    let still: Bool

    var body: some View {
        let color = Color(uiColor: voice.map { CallVoiceLook.glow($0.name) } ?? .black)
        let speaking = voice.map { samples.state($0) == .playing } ?? false
        ZStack {
            Color.black
            // One gradient whose colours animate, so the change is a dissolve from one light to the next with no dip between.
            RadialGradient(colors: [color.opacity(0.34), color.opacity(0.1), .clear], center: Self.centre, startRadius: 0, endRadius: 560)
            if !still, speaking {
                TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                    RadialGradient(colors: [color.opacity(0.22), .clear], center: Self.centre, startRadius: 0, endRadius: 300)
                        .opacity(Double(samples.glowLevel(at: context.date)))
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: voice?.name)
        .animation(.easeInOut(duration: 0.25), value: speaking)
    }

    /// The orb's middle, about.
    static let centre = UnitPoint(x: 0.5, y: 0.38)
}

/// One voice's page. Its orb is the sample's control: it listens until tapped or its page lands, works while the sample
/// is on its way, and speaks with it, moving with its loudness. Below the name, two lines are always kept, so the name
/// stays put from page to page: the accent where it isn't the user's own, and what stops the sample, if anything.
private struct CallVoicePage: View {
    let voice: CallVoice
    let state: VoiceSamples.State
    let samples: VoiceSamples
    let hueTurn: Double
    var toggle: () -> Void
    @State private var loadingSince: Date?
    @ScaledMetric(relativeTo: .largeTitle) private var nameSize: CGFloat = 34
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mood: CallMood {
        switch state {
        case .loading: .thinking
        case .playing: .speaking
        default: .listening
        }
    }

    private var playable: Bool { voice.sample == true && state != .unavailable }

    var body: some View {
        VStack(spacing: Space.l) {
            Button(action: toggle) {
                TimelineView(.animation(minimumInterval: 1 / 30, paused: state != .playing && state != .loading)) { context in
                    CallOrb(look: CallOrbLook(mood), levels: CallLevels(you: 0, voice: state == .playing ? samples.level(at: context.date) : 0),
                            hueTurn: hueTurn)
                        .opacity(waiting(at: context.date))
                }
                .contentShape(.circle)
            }
            .buttonStyle(.plain)
            // Dimmed, not greyed: the voice's colour stays its own.
            .opacity(playable ? 1 : 0.45)
            .allowsHitTesting(playable)
            .frame(maxWidth: 320, maxHeight: 320)
            .padding(.horizontal, Space.xl)
            .layoutPriority(-1)
            VStack(spacing: Space.xs) {
                Text(CallVoiceLook.name(voice))
                    .font(.system(size: nameSize, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(CallVoiceLook.accent(voice) ?? " ")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                note
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, Space.l)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: state, initial: true) { _, now in loadingSince = now == .loading ? .now : nil }
    }

    /// A sample slow to come (a live one is made in about a second) dims the orb in a slow pulse until it plays, so the
    /// page doesn't look settled while it waits; under Reduce Motion it dims and holds.
    private func waiting(at date: Date) -> Double {
        guard state == .loading, let since = loadingSince else { return 1 }
        let waited = date.timeIntervalSince(since) - Self.patience
        guard waited > 0 else { return 1 }
        if reduceMotion { return 1 - 0.4 * min(waited / 0.3, 1) }
        return 0.6 + 0.4 * (0.5 + 0.5 * cos(2 * .pi * waited / 1.6))
    }

    /// A sample at hand plays sooner than this, and shows no wait.
    static let patience = 0.3

    /// One line's height whatever it says.
    @ViewBuilder private var note: some View {
        ZStack {
            Text("Retry").fontWeight(.semibold).hidden()
            if !playable {
                Text("No preview").foregroundStyle(.white.opacity(0.55))
            } else if state == .failed {
                HStack(spacing: Space.xs) {
                    Text("Couldn't load this sample.").foregroundStyle(.white.opacity(0.7))
                    Button("Retry", action: toggle)
                        .fontWeight(.semibold)
                        .tint(.white)
                }
                .transition(.opacity)
            }
        }
    }
}

/// The voice step's one button, Start Call or Done, with what stopped it above.
struct CallSetupDoneBar: View {
    let title: String
    let working: Bool
    let failure: String?
    let disabled: Bool
    var hint: String?
    var action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: Space.xs) {
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
            }
            Button(action: action) {
                ZStack {
                    Text(title).opacity(working ? 0 : 1)
                    if working { ProgressView().tint(.white) }
                }
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(working || disabled)
            .accessibilityHint(hint ?? "")
        }
        .frame(maxWidth: 520)
        .padding(.horizontal, Space.l)
        .padding(.bottom, Space.m)
        .animation(Motion.snappy(reduceMotion), value: failure)
    }
}
