import SideASessionKit
import ServiceManagement
import SwiftUI

struct GeneralSettings: View {
    @Bindable var store: AccountStore
    @ObservedObject var updates: Updates
    @Environment(\.settingsPaneActive) private var paneActive
    @State private var launchError: String?
    @State private var launchAtLogin = false
    var body: some View {
        let syncFolder = store.syncFolder
        Form {
            Section {
                Toggle("Open at login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                    .settingsRow(.openAtLogin)
                Toggle("Keep in the Dock with no window open", isOn: Binding(get: { !store.config.menuBarOnly }, set: { store.setMenuBarOnly(!$0) }))
                    .settingsRow(.menuBarOnly)
                KeepAwakeSettings(keepAwake: store.keepAwake)
                Toggle(isOn: Binding(get: { store.config.sync == true }, set: { store.setSync($0) })) {
                    Text("Sync with your other Macs")
                    if syncFolder == nil { Text("Needs iCloud Drive.") }
                }.disabled(syncFolder == nil && store.config.sync != true)
                    .settingsRow(.sync)
            } footer: {
                if let launchError { Text(launchError).foregroundStyle(.red) }
                if let error = store.keepAwake.error { Text(error).foregroundStyle(.red) }
            }
            Section("Appearance") {
                AppIconPicker().settingsRow(.appIcon)
                PlayerToggle().settingsRow(.player)
            }
            Section("Updates") {
                Toggle("Update automatically", isOn: $updates.automaticallyUpdates).settingsRow(.updates)
                LabeledContent { UpdateButton(updates: updates) } label: {
                    Text("Side A \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                }
            }
            Section("Privacy") {
                UsagePreference(analytics: store.analytics).settingsRow(.privacy)
                LabeledContent {
                    Button("Save Diagnostics…") { store.saveDiagnostics(updateError: updates.failure) }
                } label: { Link("Privacy Details", destination: URL(string: "https://getsidea.com/index.md")!) }
            }
        }
        .formStyle(.grouped)
        .onChange(of: paneActive, initial: true) { if paneActive { refreshLaunchAtLogin() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if paneActive { refreshLaunchAtLogin() }
        }
    }

    private func refreshLaunchAtLogin() { launchAtLogin = SMAppService.mainApp.status == .enabled }

    private func setLaunchAtLogin(_ enabled: Bool) {
        launchError = nil
        do { enabled ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
        catch { launchError = "Open at login could not be changed: \(error.localizedDescription)" }
        refreshLaunchAtLogin()
    }
}

@MainActor final class AccountSettingsState {
    let observers = NotificationBag()
    private var providerStore: ProvidersController?

    func providers(root: URL, demo: Bool) -> ProvidersController {
        if let providerStore { return providerStore }
        let controller = ProvidersController(root: root, demo: demo)
        providerStore = controller
        return controller
    }
    private var checkedAt = Date.distantPast
    private var folder: URL?

    func syncFolder() -> URL? {
        guard Date().timeIntervalSince(checkedAt) >= 30 else { return folder }
        let drive = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        folder = FileManager.default.fileExists(atPath: drive.path) ? drive.appendingPathComponent("Side A") : nil
        checkedAt = Date()
        return folder
    }
}
