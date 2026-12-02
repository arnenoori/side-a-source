import ServiceManagement
import SwiftUI

struct GeneralSettings: View {
    @Bindable var store: AccountStore
    @ObservedObject var updates: Updates
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    var body: some View {
        Form {
            Section {
                Toggle("Open at login", isOn: Binding(get: { launchAtLogin }, set: { store.setLaunchAtLogin($0); launchAtLogin = SMAppService.mainApp.status == .enabled }))
                    .settingsRow(.openAtLogin)
                Toggle("Show only in the menu bar", isOn: Binding(get: { store.config.menuBarOnly }, set: { store.setMenuBarOnly($0) }))
                    .settingsRow(.menuBarOnly)
                KeepAwakeSettings(keepAwake: store.keepAwake)
                Toggle(isOn: Binding(get: { store.config.sync == true }, set: { store.setSync($0) })) {
                    Text("Sync with your other Macs")
                    Text(store.syncFolder == nil ? "Needs iCloud Drive." : "Through iCloud Drive; logins stay on each Mac.")
                }.disabled(store.syncFolder == nil && store.config.sync != true)
                    .settingsRow(.sync)
            } footer: {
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
    }
}
