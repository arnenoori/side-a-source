import SwiftUI

struct NotificationSettings: View {
    @Bindable var store: AccountStore

    var body: some View {
        Form {
            NotificationSections(store: store)
        }
        .formStyle(.grouped)
    }
}

struct NotificationSections: View {
    @Bindable var store: AccountStore
    @AppStorage(Sounds.enabledKey) private var sounds: Bool = PreferencesMirror.fallback(Sounds.enabledKey)
    @AppStorage(Sounds.volumeKey) private var volume: Double = PreferencesMirror.fallback(Sounds.volumeKey)
    @AppStorage(WaitingNotifier.enabledKey) private var notifyWaiting: Bool = PreferencesMirror.fallback(WaitingNotifier.enabledKey)
    @AppStorage(AccountStore.weeklyAlertKey) private var weeklyAlert: Double = PreferencesMirror.fallback(AccountStore.weeklyAlertKey)

    var body: some View {
        Section {
            Toggle("A session needs you", isOn: $notifyWaiting)
            .onChange(of: notifyWaiting) {
                if notifyWaiting { WaitingNotifier.requestPermission() }
                store.startNotifications()
            }
            .settingsRow(.sessionNeedsYou)
            Picker("An account's week passes", selection: $weeklyAlert) {
                Text("Off").tag(0.0)
                ForEach([50.0, 75.0, 80.0, 90.0], id: \.self) { Text("\(Int($0))%").tag($0) }
            }
            .settingsRow(.weeklyAlert)
        } header: {
            Text("Banners")
        }
        Section("Sound") {
            Toggle("Sound effects", isOn: $sounds).settingsRow(.soundEffects)
            if sounds {
                LabeledContent("Volume") {
                    Slider(value: $volume, in: 0.1...1) { editing in if !editing { Sounds.play(.trackChange) } }
                        .frame(width: 160)
                }
                .settingsRow(.volume)
            }
        }
        .settingsAnimation(value: sounds)
    }
}
