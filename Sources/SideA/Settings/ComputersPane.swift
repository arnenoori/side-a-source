import SwiftUI

/// The computers this Mac sends sessions to. Linking goes through this Mac's Remote server, so Remote's switch is at the
/// top here too, on or off, as it is in iPhone; with it off the list stays, and Link a Computer waits for it.
struct ComputersPane: View {
    @Bindable var store: AccountStore

    var body: some View {
        Form {
            Section { RemoteToggle(store: store).settingsMirror(.remote) }
            ComputersSection(remote: store.remote)
        }
        .formStyle(.grouped)
        .settingsAnimation(value: store.remote.computers.all.isEmpty)
    }
}
