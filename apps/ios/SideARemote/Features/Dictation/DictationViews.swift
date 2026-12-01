import SideAProtocol
import SwiftUI

/// The composer bar while a dictation runs or has something to say, each control where the bar's own was: Cancel where +
/// was, the clock, the state or what went wrong where the model chip was, and Done where Send is. Words change in place,
/// never cross-faded, so no two are ever seen on top of each other.
struct DictationControls: View {
    let dictation: Dictation
    @Environment(\.openURL) private var openURL
    @State private var confirmsDiscard = false

    var body: some View {
        HStack(spacing: Space.xxs) {
            cancel
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .keepsGlowClear()
            middle
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            trailing
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .transaction { $0.animation = nil }
    }

    private var cancel: some View {
        Button { dictation.asksToDiscard ? (confirmsDiscard = true) : dictation.cancel() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .background { Circle().fill(Color(.tertiarySystemFill)) }
                .compositingGroup()
                .frame(width: 44, height: 44)
                .contentShape(.rect)
                .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(cancelLabel)
        .confirmationDialog("Discard recording?", isPresented: $confirmsDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { dictation.cancel() }
            Button("Keep", role: .cancel) {}
        }
    }

    private var cancelLabel: String {
        switch dictation.phase {
        case .failed: dictation.canRetry ? "Discard recording" : "Close"
        case .denied: "Close"
        default: "Cancel dictation"
        }
    }

    @ViewBuilder private var middle: some View {
        switch dictation.phase {
        case .recording:
            clock
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .keepsGlowClear()
        case .transcribing:
            Text("Transcribing…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .keepsGlowClear()
        case .failed(let text):
            message(text)
        case .denied:
            message("Side A can't use the microphone. Turn it on in Settings.")
        case .idle:
            EmptyView()
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, Space.xs)
    }

    @ViewBuilder private var trailing: some View {
        switch dictation.phase {
        case .recording:
            // A check, not a square: the square in this place stops the agent.
            Button { dictation.finish() } label: {
                ComposerRound(symbol: "checkmark", size: 15, weight: .bold, foreground: AnyShapeStyle(Color.white), fill: AnyShapeStyle(.tint))
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .accessibilityLabel("Stop and transcribe")
        case .failed where dictation.canRetry:
            textButton("Retry") { dictation.retry() }
        case .denied:
            textButton("Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
        default:
            EmptyView()
        }
    }

    private func textButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // In the label, so all of it answers a tap.
            Text(title)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.borderless)
        .padding(.trailing, Space.xs)
    }

    private var clock: some View {
        let left = Dictation.limit - dictation.elapsed
        let closing = left <= Dictation.closing
        let shown = Duration.seconds(closing ? max(left, 0) : dictation.elapsed).formatted(.time(pattern: .minuteSecond))
        return Text(closing ? "\(shown) left" : shown)
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(closing ? AnyShapeStyle(Color.amberText) : AnyShapeStyle(.secondary))
            .accessibilityLabel(closing ? "Recording, \(shown) left of \(Int(TranscribeRoute.longest / 60)) minutes" : "Recording, \(shown)")
    }
}

struct DictationNote: View {
    let dictation: Dictation

    var body: some View {
        if let note = dictation.note {
            Label(note, systemImage: "waveform")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Space.xs)
                .transition(.opacity)
        }
    }
}

extension View {
    /// The glow along the card's foot while it listens, under what the card holds and kept out from behind the bar's
    /// controls and words.
    func dictating(_ dictation: Dictation) -> some View {
        backgroundPreferenceValue(DictationGlowClearance.self) { kept in
            GeometryReader { proxy in
                DictationGlow(dictation: dictation, radius: ComposerCard.radius, clearTo: kept.leading.map { proxy[$0].maxX }.max() ?? 0,
                              clearFrom: kept.trailing.map { proxy[$0].minX }.min())
            }
        }
    }

    /// Marks a control or words in the dictation bar that the beam keeps out from behind.
    fileprivate func keepsGlowClear() -> some View {
        anchorPreference(key: DictationGlowClearance.self, value: .bounds) { DictationGlowClearance.Kept(leading: [$0]) }
    }

    /// Marks the bar's own trailing controls, where the beam ends short of as the words land.
    func keepsGlowShort() -> some View {
        anchorPreference(key: DictationGlowClearance.self, value: .bounds) { DictationGlowClearance.Kept(trailing: [$0]) }
    }

    /// While a dictation runs or waits on a retry, the field shows what it holds and keeps its caret, where the words go.
    func heldWhileDictating(_ dictation: Dictation) -> some View {
        allowsHitTesting(!dictation.isActive)
    }

    func dictation(_ dictation: Dictation, text: Binding<String>, selection: Binding<NSRange>, focused: Binding<Bool>,
                   session: RemoteSession?, project: String? = nil, shelf: String? = nil) -> some View {
        modifier(DictationLink(dictation: dictation, text: text, selection: selection, focused: focused, session: session, project: project,
                               shelf: shelf))
    }
}

private struct DictationLink: ViewModifier {
    let dictation: Dictation
    @Binding var text: String
    @Binding var selection: NSRange
    @Binding var focused: Bool
    let session: RemoteSession?
    let project: String?
    let shelf: String?
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .onAppear(perform: link)
            .onChange(of: session?.id) { link() }
            .onChange(of: project) { link() }
            .onChange(of: shelf) { link() }
            .onChange(of: ObjectIdentifier(model)) { link() }
            .onChange(of: DictationShelf.shared.keys) { dictation.adopt() }
            .onDisappear { dictation.leave() }
            #if DEBUG
            .task { await DictationDemo.run(dictation) }
            #endif
            .sensoryFeedback(.start, trigger: dictation.starts)
            .sensoryFeedback(.stop, trigger: dictation.stops)
            .sensoryFeedback(.success, trigger: dictation.landings)
            .sensoryFeedback(.warning, trigger: dictation.misses)
            .sensoryFeedback(.error, trigger: dictation.failures)
            .sensoryFeedback(.error, trigger: dictation.phase) { _, new in new == .denied }
            .animation(Motion.smooth(reduceMotion), value: dictation.note)
    }

    private func link() {
        dictation.target = Dictation.Target(text: $text, selection: $selection, focused: $focused, model: model, session: session, project: project,
                                            shelf: shelf)
        dictation.adopt()
    }
}
