import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

struct SettingsView: View {
    @Environment(AppRoot.self) private var root
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = false
    @AppStorage(PrefKey.terminalFontSize) private var fontSize = 13
    @AppStorage(AppLock.key) private var requireFaceID = true
    @AppStorage(Theme.key, store: SharedStorage.defaults) private var theme = Theme.system
    @AppStorage(DictationPrefs.key, store: SharedStorage.defaults) private var dictatesOnPhone = false

    var body: some View {
        Form {
            Section {
                ForEach(root.macs, id: \.macID) { mac in
                    NavigationLink(value: SettingsPage.mac(mac.macID)) { MacRow(mac: mac.mac) }
                }
                Button("Pair Another \(root.macs.map(\.mac.kind).shared.titleNoun)", systemImage: "plus") { pairing = true }
                if root.reviewing {
                    Button("Leave Demo", systemImage: "rectangle.portrait.and.arrow.right") { root.leaveDemo() }
                }
            } header: {
                Text(root.macs.map(\.mac.kind).shared.titlePlural)
            }
            if !root.macs.isEmpty {
                Section {
                    NavigationLink(value: SettingsPage.notifications) { NotificationsSummaryRow(title: "Notifications", macs: root.macs) }
                }
            }
            if root.macs.count == 1, let mac = root.macs.first, mac.tools.setsUpCalls { CallsSettingsSection(model: mac) }
            Section("Appearance") {
                Picker("Theme", selection: $theme) {
                    ForEach(Theme.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("Accent") { AccentPicker().frame(maxWidth: 260) }
                AppIconStrip()
            }
            Section("Sessions") {
                Picker("While Working", selection: Binding(
                    get: { root.tips.workingDelivery },
                    set: { root.setWorkingDelivery($0) }
                )) {
                    ForEach(WorkingDeliveryDefault.allCases) { Text($0.title).tag($0) }
                }
                Picker("Group By", selection: choice(\.groupBy)) {
                    ForEach(GroupBy.allCases) { Text($0.title).tag($0) }
                }
                Picker("Sort By", selection: choice(\.sortBy)) {
                    ForEach(SortBy.allCases) { Text($0.title).tag($0) }
                }
            }
            if let transcriber = root.macs.first(where: { $0.tools.can(.transcribe) }) {
                Section("Dictation") {
                    Picker("Transcribe On", selection: $dictatesOnPhone) {
                        Text(transcriber.mac.name).tag(false)
                        Text("This \(ThisDevice.kind)").tag(true)
                    }
                }
            }
            Section("Security") {
                Toggle("Require \(Biometry.current.name)", isOn: $requireFaceID)
            }
            Section("Terminal") {
                Stepper(value: $fontSize, in: 10...18) {
                    LabeledContent("Font size") { Text("\(fontSize) pt").monospacedDigit() }
                }
                Text(verbatim: "$ swift test --filter SendKey \u{2713}")
                    .font(.system(size: CGFloat(fontSize), design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
            Section {
                NavigationLink("Privacy", value: SettingsPage.privacy)
                NavigationLink("Acknowledgements", value: SettingsPage.acknowledgements)
                Link("Contact Support", destination: Support.mail)
            } header: {
                Text("About")
            } footer: {
                Text(versionLine)
                    .font(.caption2)
                    .monospacedDigit()
                    .textSelection(.enabled)
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .navigationDestination(for: SettingsPage.self) { page in
            switch page {
            case .privacy: PrivacyView()
            case .acknowledgements: AcknowledgementsView()
            case .notifications: NotificationsPage(macID: nil)
            case .macNotifications(let id): NotificationsPage(macID: id)
            case .mac, .name, .test: MacPage(page: page)
            }
        }
        .fullScreenCover(isPresented: $pairing) { ScannerScreen(title: "Pair Another \(root.macs.map(\.mac.kind).shared.titleNoun)") }
    }

    private func choice<Value>(_ key: ReferenceWritableKeyPath<SessionsStore, Value>) -> Binding<Value> {
        Binding { root.current.sessions[keyPath: key] } set: { value in for mac in root.macs { mac.sessions[keyPath: key] = value } }
    }

    private var versionLine: String {
        let macs = root.macs.compactMap { mac in mac.link?.hello.map { (name: mac.mac.name, hello: $0) } }
        let lines = macs.map { "\(macs.count == 1 ? $0.hello.mac.kind.titleNoun : $0.name) \($0.hello.versionLine)" }
        return ([Hello.version(ClientInfo.current.version, build: ClientInfo.current.build)] + lines).joined(separator: " · ")
    }
}

/// A page pushed inside Settings, as a value so the tab can hold the path: an iPad window changing width builds the
/// tab view again, and a page known only to its link would close.
enum SettingsPage: Hashable {
    case mac(String), name(String), test(String), privacy, acknowledgements
    /// Every computer's notification switches, and one computer's when several are paired.
    case notifications, macNotifications(String)
}

enum Support {
    static let address = "support@getsidea.com"
    static let mail = URL(string: "mailto:\(address)")!
}

private struct PrivacyView: View {
    var body: some View {
        Form {
            Text("Side A Remote collects nothing. Sessions go only between your \(ThisDevice.kind) and \(PairedMac.all().map(\.endpoint.kind).shared.your()). The push relay sees device tokens and encrypted payloads.")
            Section("Questions") {
                Link(Support.address, destination: Support.mail)
            }
        }
        .navigationTitle("Privacy")
    }
}

private struct AcknowledgementsView: View {
    private let items = [("SwiftTerm", "MIT License"), ("Codeman", "MIT License"), ("Paseo", "Apache License 2.0 · changed files marked"), ("Happy", "MIT License")]

    var body: some View {
        List(items, id: \.0) { item in
            VStack(alignment: .leading, spacing: 2) {
                Text(item.0)
                Text(item.1).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Acknowledgements")
    }
}

private struct MacRow: View {
    let mac: MacConnection
    @State private var now = Date.now

    private var subtitle: String {
        if mac.shown == .offline(.noNetwork) {
            if let seen = ConnectionNotice.lastSeen(mac.lastSeen, now: now), !seen.isEmpty {
                return "\(ConnectionNotice.phoneOffline) · \(seen)"
            }
            return ConnectionNotice.phoneOffline
        }
        let status = MacCardStatus(mac.shown, route: mac.route, host: mac.kind, lastSeen: mac.lastSeen, now: now, tried: mac.lastTriedAt)
        if let seen = status.seen, !seen.isEmpty, mac.shown != .live {
            return "\(status.title) · \(seen)"
        }
        return status.title
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: mac.symbol)
                .foregroundStyle(mac.tagColor.map { AnyShapeStyle($0.color) } ?? AnyShapeStyle(.secondary))
                .frame(width: 28)
                .overlay(alignment: .bottomTrailing) { ConnectionDot(state: mac.shown, tried: mac.lastTriedAt).offset(x: 2, y: 2) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Space.xs) {
                    Text(mac.name).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    if let label = mac.tagLabel { MacTagBadge(label: label, color: mac.tagColor) }
                }
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .modifier(ConnectionClock(state: mac.shown, tried: mac.lastTriedAt, now: $now))
    }
}

struct MacNameView: View {
    private enum Field: Hashable { case name, label }

    let mac: MacConnection
    let macID: String
    var persist = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppRoot.self) private var root: AppRoot?
    @State private var text: String
    @State private var initialName: String
    @State private var nameEdited = false
    @State private var label: String
    @State private var color: MacTagColor?
    @State private var presetTaps = 0
    @FocusState private var field: Field?

    init(mac: MacConnection, macID: String, persist: Bool = true) {
        self.mac = mac
        self.macID = macID
        self.persist = persist
        _text = State(initialValue: mac.name)
        _initialName = State(initialValue: mac.name)
        _label = State(initialValue: mac.tagLabel ?? "")
        _color = State(initialValue: mac.tagColor)
    }

    private var canResetName: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return mac.isNicknamed || (nameEdited && !trimmed.isEmpty && trimmed != mac.reportedName)
    }

    var body: some View {
        Form {
            Section("Name") {
                HStack {
                    TextField(mac.reportedName, text: $text)
                        .focused($field, equals: .name)
                        .submitLabel(.done)
                        .onSubmit { field = nil }
                    if !text.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") {
                            text = ""
                            nameEdited = true
                        }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.tertiary)
                        .buttonStyle(.borderless)
                    }
                }
                if mac.isNicknamed {
                    LabeledContent("Reported Name", value: mac.reportedName)
                }
                if canResetName {
                    Button("Use Reported Name") {
                        text = mac.reportedName
                        nameEdited = false
                        mac.rename(nil, macID: macID, persist: persist)
                        refreshWidgetsIfRenamed()
                    }
                }
            }
            Section("Label") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.xs) {
                        ForEach(MacTags.presets, id: \.self) { preset in
                            let chosen = label.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(preset) == .orderedSame
                            Button {
                                presetTaps += 1
                                withAnimation(Motion.smooth(reduceMotion)) { label = chosen ? "" : preset }
                            } label: {
                                HStack(spacing: 5) {
                                    if chosen {
                                        if let color {
                                            MacColorDot(color: color, size: 7)
                                        } else {
                                            Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(.tint)
                                        }
                                    }
                                    Text(preset).font(.subheadline.weight(chosen ? .semibold : .medium)).foregroundStyle(.primary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    chosen
                                        ? (color.map { AnyShapeStyle($0.color.opacity(0.18)) } ?? AnyShapeStyle(.tint.opacity(0.16)))
                                        : AnyShapeStyle(Color(.tertiarySystemFill)),
                                    in: .capsule
                                )
                                .overlay {
                                    if chosen {
                                        Capsule().strokeBorder(color.map { AnyShapeStyle($0.color) } ?? AnyShapeStyle(.tint), lineWidth: 1.5)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(chosen ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 2)
                }
                .sensoryFeedback(.selection, trigger: presetTaps)
                HStack {
                    TextField("Custom label", text: $label)
                        .focused($field, equals: .label)
                        .submitLabel(.done)
                        .onSubmit { field = nil }
                    if !label.isEmpty {
                        Button("Clear Label", systemImage: "xmark.circle.fill") { label = "" }
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.tertiary)
                            .buttonStyle(.borderless)
                    }
                }
            }
            Section("Color") {
                MacColorPicker(selection: $color)
            }
        }
        .navigationTitle("Name & Label")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: text) { old, next in
            if old != next { nameEdited = true }
        }
        .onChange(of: label) { _, next in
            if next.count > MacTags.maxLabelLength {
                label = String(next.prefix(MacTags.maxLabelLength))
            }
        }
        .onChange(of: color) { _, next in
            mac.setTagColor(next, macID: macID, persist: persist)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { save() }
        }
        .onDisappear { save() }
    }

    private func save() {
        if nameEdited {
            mac.rename(text == mac.reportedName ? nil : text, macID: macID, persist: persist)
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = mac.name }
            nameEdited = false
        }
        mac.setTagLabel(label, macID: macID, persist: persist)
        mac.setTagColor(color, macID: macID, persist: persist)
        if mac.isNicknamed || mac.tagLabel != nil || mac.tagColor != nil {
            root?.tips.dismiss(.labelComputers)
        }
        refreshWidgetsIfRenamed()
    }

    private func refreshWidgetsIfRenamed() {
        guard mac.name != initialName else { return }
        initialName = mac.name
        WidgetPublisher.shared.refresh()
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
        .accessibilityLabel(option?.name ?? "None")
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}
