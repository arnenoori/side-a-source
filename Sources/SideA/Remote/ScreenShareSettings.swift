import AppKit
import SideAProtocol
import SwiftUI

struct ScreenShareSection: View {
    let share: ScreenShare

    @Environment(\.settingsPaneActive) private var paneActive
    @State private var reopenFailure: String?

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { share.on }, set: { share.setOn($0) })) {
                Text("Show this Mac's screen on iPhone")
            }
            .settingsRow(.screenShare)
            if share.on {
                if !share.recording {
                    LabeledContent {
                        if share.askedToRecord { Button("Reopen Side A") { Task { await reopen() } } }
                        Button("Allow…") { share.ask(.screenRecording) }
                    } label: {
                        warning("Allow Side A in Screen Recording")
                        if let reopenFailure { Text(reopenFailure) }
                        else if share.askedToRecord { Text("Then reopen Side A.") }
                    }
                }
                Toggle("Allow clicks and typing from iPhone", isOn: Binding(get: { share.control }, set: { share.setControl($0) }))
                .settingsRow(.screenControl)
                if share.control, !share.accessibility {
                    LabeledContent {
                        Button("Allow…") { share.ask(.accessibility) }
                    } label: {
                        warning("Allow Side A in Accessibility")
                    }
                }
                if let watcher = share.watcher {
                    LabeledContent {
                        Button("End") { share.end() }
                    } label: {
                        Label {
                            Text("\(watcher.name) is \(watcher.mode == .control && share.control ? "controlling" : "watching")")
                            Text("Since \(watcher.since.formatted(date: .omitted, time: .shortened))" + (watcher.route == .relay ? " · through the relay" : ""))
                        } icon: {
                            Image(systemName: "display").foregroundStyle(.purple)
                        }
                    }
                }
            }
        } header: {
            Text("Screen")
        }
        .settingsAnimation(value: share.on)
        .settingsAnimation(value: share.control)
        .task(id: paneActive) {
            guard paneActive else { return }
            // Permissions are granted in System Settings, which tells no one; asked again while this is open.
            while !Task.isCancelled {
                share.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func reopen() async {
        do { try await AppCopies.reopen() } catch { reopenFailure = "Side A couldn't reopen. Quit it and open it again." }
    }

    private func warning(_ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow) }
    }
}

struct ScreenShareLine: View {
    let share: ScreenShare

    var body: some View {
        if let watcher = share.watcher {
            HStack(spacing: 6) {
                Image(systemName: "display").foregroundStyle(.purple)
                Text("\(watcher.name) is \(watcher.mode == .control && share.control ? "controlling" : "viewing") this screen").lineLimit(1)
                Spacer()
                Button("End") { share.end() }.controlSize(.small)
            }
            .font(.system(size: 11, weight: .medium))
            .accessibilityElement(children: .combine)
        }
    }
}
