import SwiftUI

/// Keep awake's rows, in General's first group; its error goes in that group's footer.
struct KeepAwakeSettings: View {
    @Bindable var keepAwake: KeepAwakeController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            KeepAwakeToggle(keepAwake: keepAwake).settingsRow(.keepAwake)
            if keepAwake.settings.enabled && keepAwake.offersLid || keepAwake.settings.lidClosed || keepAwake.busy {
                Toggle("Also with the lid closed", isOn: Binding(get: { keepAwake.settings.lidClosed }, set: { value in Task { await keepAwake.setLidClosed(value) } }))
                    .disabled(keepAwake.busy)
                    .padding(.leading, 18)
                    .settingsRow(.lidClosed)
                if keepAwake.settings.lidClosed {
                    HelperApproval(keepAwake: keepAwake)
                    Toggle("Also on battery", isOn: Binding(get: { keepAwake.settings.onBattery }, set: { keepAwake.setOnBattery($0) }))
                        .padding(.leading, 18)
                        .settingsRow(.onBattery)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: keepAwake.settings)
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
    @Environment(\.settingsPaneActive) private var paneActive

    var body: some View {
        Group {
            switch keepAwake.helper {
            case .ready:
                Label("Approved in Login Items", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .needsApproval:
                HStack {
                    Label("Approve in Login Items.", systemImage: "lock.circle")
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
                Label("Move Side A to Applications.", systemImage: "exclamationmark.circle")
            }
        }
        .font(.callout)
        .task(id: "\(paneActive)-\(keepAwake.helper)") {
            guard paneActive else { return }
            keepAwake.refreshHelper()
            while keepAwake.helper == .needsApproval, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                keepAwake.refreshHelper()
            }
        }
    }
}
