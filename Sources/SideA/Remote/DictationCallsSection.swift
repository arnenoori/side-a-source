import SideACore
import SideAProtocol
import SwiftUI

/// Settings > iPhone > Dictation and Calls: the OpenAI key both go through, the model dictation uses, and calls from the
/// iPhone. The key's row shows what the key is doing and holds whatever changes it. Only Test reaches OpenAI, and only when
/// chosen: adding a key just keeps it.
struct DictationCallsSection: View {
    let transcription: RemoteTranscription
    let calls: CallBroker
    @State private var entered = ""
    @State private var replacing = false
    @State private var keyFocus = false
    @State private var removing = false
    /// Custom was picked while the model is still one of the list's: the field below waits for an id.
    @State private var customPicked = false
    @State private var typed = ""
    /// A bordered button's laid-out height, measured: every state of the key's row is at least that tall.
    @State private var controlHeight: CGFloat?
    @FocusState private var typing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    private enum ModelChoice: Hashable { case preset(String), custom }

    private struct Look: Equatable {
        var key: KeyRowLook
        var custom, calling: Bool
    }

    private static let voices = LiveCall.voices.sorted()
    private static let price = "\(LiveCall.pricePerMinute.formatted(.currency(code: "USD"))) a minute"
    private static let billing = URL(string: "https://platform.openai.com/settings/organization/billing/overview")
    /// Where keys are made, and where a restricted one's permissions change.
    private static let keysPage = URL(string: "https://platform.openai.com/api-keys")

    var body: some View {
        Section("Dictation and Calls") {
            keyRow.settingsRow(.openAIKey)
            Picker("Transcribe with", selection: modelChoice) {
                ForEach(RemoteTranscription.presets, id: \.self) { Text($0).tag(ModelChoice.preset($0)) }
                Divider()
                // No dialog follows: the field appears in the next row.
                Text("Custom").tag(ModelChoice.custom)
            }
            if showsCustom { modelField }
            Toggle(isOn: Binding(get: { calling }, set: { calls.set($0) })) {
                // Dimmed with the switch: a form's labels stay dark when their control is disabled.
                HStack {
                    Text("Call sessions from iPhone").foregroundStyle(transcription.hasKey ? .primary : .secondary)
                    Spacer()
                    Text(Self.price).foregroundStyle(transcription.hasKey ? .secondary : .tertiary).monospacedDigit()
                }
            }
            .disabled(!transcription.hasKey)
            .accessibilityLabel("Call sessions from iPhone, \(Self.price)")
            .settingsRow(.calls)
            if calling {
                Picker("Voice", selection: Binding(get: { calls.voice }, set: { calls.setVoice($0) })) {
                    ForEach(Self.voices, id: \.self) { Text($0.capitalized).tag($0) }
                }
            }
        }
        // One style for both menus, so Transcribe with and Voice match.
        .pickerStyle(.menu)
        .animation(motion, value: look)
        .onAppear {
            transcription.load()
            if showsCustom { typed = transcription.model }
        }
        .onDisappear(perform: commitTyped)
        .onChange(of: transcription.hasKey) {
            replacing = false
            entered = ""
        }
        .onChange(of: transcription.test) { _, test in announce(test) }
    }

    private var motion: Animation? { reduceMotion ? nil : .default }

    private var look: Look {
        Look(key: KeyRowLook(transcription, replacing: replacing), custom: showsCustom, calling: calling)
    }

    /// Calls without a key are off whatever was last chosen: a call needs the key.
    private var calling: Bool { transcription.hasKey && calls.on }

    // MARK: The key

    private var keyRow: some View {
        let row = KeyRowLook(transcription, replacing: replacing)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("OpenAI key")
                Spacer(minLength: 12)
                if row.entry { entry } else { saved(row) }
            }
            // No key, checking and saved are all one height, so the rows below stay put as the state changes.
            .frame(minHeight: controlHeight)
            .background(alignment: .trailing) {
                Button("Add") {}
                    .disabled(true)
                    .hidden()
                    .accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlHeight = $0 }
            }
            // The row's full width, so a problem reads as one line; one that wraps hangs under its words.
            if let status = row.status {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(status).foregroundStyle(.primary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var entry: some View {
        let cancel: (() -> Void)? = replacing ? { stopReplacing() } : nil
        let title: LocalizedStringKey = replacing ? "Replace" : "Add"
        let spoken: LocalizedStringKey = replacing ? "Replace Key" : "Add Key"
        let empty = entered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 8) {
            if !replacing { Button("Get Key") { open(Self.keysPage) }.buttonStyle(.link) }
            KeyField(text: $entered, wantsFocus: $keyFocus, prompt: "Paste key", onSubmit: { save() }, onCancel: cancel)
                .frame(minWidth: 160, maxWidth: 280)
            if replacing { Button("Cancel") { stopReplacing() } }
            Button(title) { save() }
                .disabled(empty)
                .accessibilityLabel(Text(spoken))
        }
    }

    private func saved(_ row: KeyRowLook) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(transcription.masked ?? "").monospaced().foregroundStyle(.secondary)
                // Its place is kept while a test runs and after, so the key doesn't move as the spinner turns to a check.
                if row.fix == nil {
                    mark(row.mark).frame(width: 16, height: 16).animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: row.mark)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken(row))
            if let fix = row.fix { Button(fix.title) { apply(fix) } }
            options(row)
        }
    }

    @ViewBuilder private func mark(_ mark: KeyRowLook.Mark?) -> some View {
        switch mark {
        case .checking?: spinner
        case .works?: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case nil: Color.clear
        }
    }

    /// The system's spinner glyph in the label colour: the small spinner's grey segments all but vanish at this size.
    @ViewBuilder private var spinner: some View {
        if #available(macOS 15, *) {
            Image(systemName: "progress.indicator")
                .symbolEffect(.variableColor.iterative.dimInactiveLayers.nonReversing, options: .repeating)
                .foregroundStyle(.primary)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    /// The last four spelled out, which VoiceOver would otherwise try to read as a word.
    private func spoken(_ row: KeyRowLook) -> Text {
        guard let ending = row.ending else { return Text(row.spoken) }
        return Text("\(row.spoken), ending in \(Text(ending).speechSpellsOutCharacters())")
    }

    private func apply(_ fix: KeyRowLook.Fix) {
        switch fix {
        case .replaceKey: startReplacing()
        case .editPermissions: open(Self.keysPage)
        case .addCredit: open(Self.billing)
        case .testAgain: runTest()
        }
    }

    /// OpenAI's own pages, in the browser: Side A itself sends nothing.
    private func open(_ page: URL?) {
        if let page { openURL(page) }
    }

    private func options(_ row: KeyRowLook) -> some View {
        Menu {
            Button(row.testTitle, action: runTest)
                .disabled(row.mark == .checking)
            Button("Replace Key…", action: startReplacing)
            Divider()
            Button("Remove Key…", role: .destructive) { removing = true }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Key Options")
        .confirmationDialog("Remove the OpenAI key from \(MacNames.computer ?? "this Mac")?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove Key", role: .destructive, action: remove)
            // Return keeps the key: removing it is never what a stray keypress does.
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text("Dictation and calls stop until you add a key again.")
        }
    }

    private func save() {
        guard !entered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        transcription.save(entered)
        guard transcription.error == nil else { return }
        entered = ""
        replacing = false
    }

    private func startReplacing() {
        entered = ""
        replacing = true
        keyFocus = true
    }

    private func stopReplacing() {
        entered = ""
        replacing = false
    }

    private func remove() {
        transcription.remove()
        replacing = false
    }

    private func runTest() { Task { await transcription.runTest() } }

    private func announce(_ test: RemoteTranscription.Test) {
        let words: String
        switch test {
        case .heard: words = "The key works."
        case .failed(let problem): words = problem.message
        case .idle, .running: return
        }
        AccessibilityNotification.Announcement(words).post()
    }

    // MARK: The model

    private var effectiveModel: String { transcription.model.isEmpty ? RemoteTranscription.presets[0] : transcription.model }

    private var showsCustom: Bool { Self.showsCustom(transcription.model, picked: customPicked) }

    /// Custom shows its field when picked, and whenever the model in use isn't one of the list's.
    static func showsCustom(_ model: String, picked: Bool) -> Bool {
        picked || !RemoteTranscription.presets.contains(model.isEmpty ? RemoteTranscription.presets[0] : model)
    }

    private var modelChoice: Binding<ModelChoice> {
        Binding {
            showsCustom ? .custom : .preset(effectiveModel)
        } set: { choice in
            switch choice {
            case .custom:
                guard !showsCustom else { return }
                typed = ""
                customPicked = true
            case .preset(let id):
                customPicked = false
                typed = ""
                transcription.setModel(id)
            }
        }
    }

    private var modelField: some View {
        LabeledContent("Model ID") {
            TextField("Model ID", text: $typed)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .frame(minWidth: 160, maxWidth: 280)
                .focused($typing)
                .onSubmit(commitTyped)
                // Picked just now: the id is what's wanted next. Shown because one is saved: the cursor stays put.
                .onAppear { if customPicked { Task { typing = true } } }
                .onChange(of: typing) { _, now in if !now { commitTyped() } }
        }
    }

    /// An empty field changes nothing: the model stays the one that was in use.
    private func commitTyped() {
        guard showsCustom else { return }
        let id = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id != transcription.model else { return }
        transcription.setModel(id)
        if RemoteTranscription.presets.contains(id) { customPicked = false }
    }
}
