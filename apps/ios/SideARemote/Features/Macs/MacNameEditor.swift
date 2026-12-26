import SideARemoteShared
import SwiftUI

/// The name, label and colour being edited for one computer. An empty name, or the computer's own, is no nickname.
struct MacNameDraft: Equatable {
    static let longest = 40

    var text: String
    var label: String
    var color: MacTagColor?
    /// A field left as it was renames nothing, so a computer renamed on the computer meanwhile keeps its new name.
    private let opened: String

    init(_ mac: MacConnection) {
        text = mac.name
        opened = mac.name
        label = mac.tagLabel ?? ""
        color = mac.tagColor
    }

    var renamed: Bool { text != opened }

    /// The computer's own name, to go back to, while the field holds another.
    func offer(own: String) -> String? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty || typed == own ? nil : own
    }

    /// What's typed stops at `longest`. The computer's own name stays whole, or going back to it would keep a cut copy, and
    /// so does a longer one given before, or picking a color would cut it.
    mutating func shorten(own: String) {
        if renamed, text != own, text.count > Self.longest { text = String(text.prefix(Self.longest)) }
        if label.count > MacTags.maxLabelLength { label = String(label.prefix(MacTags.maxLabelLength)) }
    }
}

extension MacConnection {
    func apply(_ draft: MacNameDraft, macID: String, persist: Bool = true, in defaults: UserDefaults = SharedStorage.defaults) {
        if draft.renamed { rename(draft.text, macID: macID, persist: persist, in: defaults) }
        setTagLabel(draft.label, macID: macID, persist: persist, in: defaults)
        setTagColor(draft.color, macID: macID, persist: persist, in: defaults)
    }
}

/// What to call a computer and the colour to spot it by. The one editor for both: `MacNamePage` from the computer's page,
/// `MacNameSheet` from its card.
private struct MacNameForm: View {
    @Binding var draft: MacNameDraft
    let own: String
    var focus: FocusState<Bool>.Binding
    var submit: () -> Void = {}

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField(own, text: $draft.text)
                        .focused(focus)
                        .submitLabel(.done)
                        .onSubmit(submit)
                        .accessibilityLabel("Name")
                    if !draft.text.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { draft.text = "" }
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.tertiary)
                            .buttonStyle(.borderless)
                    }
                }
                if let own = draft.offer(own: own) {
                    Button("Use “\(own)”") { draft.text = own }
                }
            }
            Section {
                LabeledContent {
                    TextField("None", text: $draft.label)
                        .multilineTextAlignment(.trailing)
                        .submitLabel(.done)
                        .accessibilityLabel("Label")
                } label: {
                    // The field says it: VoiceOver would read "Label, Label".
                    Text("Label").accessibilityHidden(true)
                }
            }
            Section { MacColorPicker(selection: $draft.color) }
        }
        .navigationTitle("Name")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: draft) { draft.shorten(own: own) }
    }
}

/// The editor as a page, pushed from the computer's own: what's in it is saved on the way out.
struct MacNamePage: View {
    let mac: MacConnection
    let macID: String
    let persist: Bool
    @Environment(AppRoot.self) private var root
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft: MacNameDraft
    @FocusState private var focused: Bool

    init(mac: MacConnection, macID: String, persist: Bool) {
        self.mac = mac; self.macID = macID; self.persist = persist
        _draft = State(initialValue: MacNameDraft(mac))
    }

    var body: some View {
        MacNameForm(draft: $draft, own: mac.reportedName, focus: $focused) { focused = false }
            .onChange(of: scenePhase) { if $1 != .active { save() } }
            .onDisappear { save() }
    }

    private func save() {
        root.save(draft, for: mac, macID: macID, persist: persist)
        draft = MacNameDraft(mac)
    }
}

/// The editor over the cards, from a card's Rename…: the keyboard is up and the name selected, so typing replaces it.
struct MacNameSheet: View {
    let mac: MacConnection
    let macID: String
    let persist: Bool
    @Environment(AppRoot.self) private var root
    @Environment(\.dismiss) private var dismiss
    @State private var draft: MacNameDraft
    @State private var selected = false
    @FocusState private var focused: Bool

    init(mac: MacConnection, macID: String, persist: Bool) {
        self.mac = mac; self.macID = macID; self.persist = persist
        _draft = State(initialValue: MacNameDraft(mac))
    }

    var body: some View {
        NavigationStack {
            MacNameForm(draft: $draft, own: mac.reportedName, focus: $focused, submit: save)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") { dismiss() }.keyboardShortcut(.cancelAction)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark", action: save)
                    }
                }
        }
        .presentationDetents([.medium, .large])
        // Cancel or Done decides about a change; a swipe would only guess.
        .interactiveDismissDisabled(draft != MacNameDraft(mac))
        .onAppear { focused = true }
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { note in
            guard !selected, let field = note.object as? UITextField else { return }
            selected = true
            field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
        }
    }

    private func save() {
        root.save(draft, for: mac, macID: macID, persist: persist)
        dismiss()
    }
}

extension AppRoot {
    fileprivate func save(_ draft: MacNameDraft, for mac: MacConnection, macID: String, persist: Bool) {
        let before = mac.name
        mac.apply(draft, macID: macID, persist: persist)
        if mac.isNicknamed || mac.tagLabel != nil || mac.tagColor != nil { tips.dismiss(.labelComputers) }
        if mac.name != before { WidgetPublisher.shared.refresh() }
    }
}

private struct MacColorPicker: View {
    @Binding var selection: MacTagColor?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let columns = [GridItem(.adaptive(minimum: 40), spacing: 0)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: Space.xxs) {
            swatch(nil)
            ForEach(MacTagColor.allCases) { option in
                swatch(option)
            }
        }
        .sensoryFeedback(.selection, trigger: selection)
    }

    private func swatch(_ option: MacTagColor?) -> some View {
        let picked = selection == option
        let ringColor = option?.color ?? Color(.secondaryLabel)
        return Button {
            withAnimation(Motion.smooth(reduceMotion)) { selection = option }
        } label: {
            Group {
                if let option {
                    Circle()
                        .fill(option.color.gradient)
                        .overlay {
                            if picked {
                                Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(.white)
                            }
                        }
                } else {
                    Circle()
                        .fill(Color(.tertiarySystemFill))
                        .overlay {
                            Image(systemName: "slash.circle").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: 28, height: 28)
            .padding(3)
            .overlay { if picked { Circle().strokeBorder(ringColor, lineWidth: 2) } }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Color, \(option?.name ?? "None")")
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}
