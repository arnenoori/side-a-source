import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

struct SettingsView: View {
    @Environment(AppRoot.self) private var root
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = false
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
            TerminalSettingsSection()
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
            case .terminalTheme: TerminalThemePage()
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
    case mac(String), name(String), test(String), privacy, acknowledgements, terminalTheme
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
            Text("Side A Remote collects nothing. Sessions go only between your \(ThisDevice.kind) and \(PairedMac.all().map(\.endpoint.kind).shared.your()), except in calls, which use OpenAI and Claude under your own accounts. Dictation uses OpenAI if you add a key. The push relay sees device tokens and encrypted payloads.")
            Section("Questions") {
                Link(Support.address, destination: Support.mail)
            }
        }
        .navigationTitle("Privacy")
    }
}

private struct AcknowledgementsView: View {
    private let items = [("SwiftTerm", "MIT License"), ("JetBrains Mono", "SIL Open Font License 1.1"), ("Codeman", "MIT License"), ("Paseo", "Apache License 2.0 · changed files marked"), ("Happy", "MIT License")]
        + TerminalTheme.credits.map { ("\($0.project) colors", $0.license) }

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
        if mac.said == .offline(.noNetwork) {
            if let seen = ConnectionNotice.lastSeen(mac.lastSeen, now: now), !seen.isEmpty {
                return "\(ConnectionNotice.phoneOffline) · \(seen)"
            }
            return ConnectionNotice.phoneOffline
        }
        let status = MacCardStatus(mac.said, route: mac.route, host: mac.kind, lastSeen: mac.lastSeen, now: now, tried: mac.lastTriedAt)
        if let seen = status.seen, !seen.isEmpty, mac.said != .live {
            return "\(status.title) · \(seen)"
        }
        return status.title
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: mac.symbol)
                .foregroundStyle(mac.tagColor.map { AnyShapeStyle($0.color) } ?? AnyShapeStyle(.secondary))
                .frame(width: 28)
                .overlay(alignment: .bottomTrailing) { ConnectionDot(state: mac.said, tried: mac.lastTriedAt).offset(x: 2, y: 2) }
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
        .modifier(ConnectionClock(state: mac.said, tried: mac.lastTriedAt, now: $now))
    }
}
