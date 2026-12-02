import SwiftUI

/// Keep awake's rows, in General's first group; its error goes in that group's footer.
struct KeepAwakeSettings: View {
    @Bindable var keepAwake: KeepAwakeController

    var body: some View {
        Group {
            KeepAwakeToggle(keepAwake: keepAwake).settingsRow(.keepAwake)
            if keepAwake.settings.enabled && keepAwake.offersLid || keepAwake.settings.lidClosed || keepAwake.busy {
                Toggle("Also with the lid closed", isOn: Binding(get: { keepAwake.settings.lidClosed }, set: { value in Task { await keepAwake.setLidClosed(value) } }))
                    .disabled(keepAwake.busy)
                    .settingsRow(.lidClosed)
                if keepAwake.settings.lidClosed {
                    HelperApproval(keepAwake: keepAwake)
                    Toggle("Also on battery", isOn: Binding(get: { keepAwake.settings.onBattery }, set: { keepAwake.setOnBattery($0) }))
                        .settingsRow(.onBattery)
                }
            }
        }
    }
}

/// General's switch, also on iPhone, which can't reach a Mac that has gone to sleep. There, off is marked.
struct KeepAwakeToggle: View {
    @Bindable var keepAwake: KeepAwakeController
    var marksOff = false

    var body: some View {
        Toggle(isOn: Binding(get: { keepAwake.settings.enabled }, set: { keepAwake.setEnabled($0) })) {
            Text("Keep awake while agents work")
            if marksOff && !keepAwake.settings.enabled {
                Text("\(Text(Image(systemName: "exclamationmark.triangle.fill")).foregroundStyle(.yellow)) This Mac can fall asleep")
            }
        }
    }
}

/// System Settings is where the user approves the helper, so the row follows its status while it waits.
private struct HelperApproval: View {
    var keepAwake: KeepAwakeController

    var body: some View {
        Group {
            switch keepAwake.helper {
            case .ready:
                Label("Approved in Login Items", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .needsApproval:
                HStack {
                    Label("Needs a one-time approval in Login Items.", systemImage: "lock.circle")
                    Spacer()
                    Button("Open Login Items") { keepAwake.openLoginItems() }
                }
            case .off:
                HStack {
                    Label("Side A's helper is off.", systemImage: "exclamationmark.circle")
                    Spacer()
                    Button("Turn On") { Task { await keepAwake.setLidClosed(true) } }
                }
            case .unavailable:
                Label("Only Side A in Applications can do this.", systemImage: "exclamationmark.circle")
            }
        }
        .font(.callout)
        .task(id: keepAwake.helper) {
            keepAwake.refreshHelper()
            while keepAwake.helper == .needsApproval, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                keepAwake.refreshHelper()
            }
        }
    }
}
