import SideAProtocol
import SideARemoteShared
import SwiftUI

/// Settings' Calls, for one Mac that takes call settings from the phone: on or off and, while on, the voice (which opens
/// the picker) and the OpenAI key (Saved, with Replace and Remove behind it). Without a key, one Set Up. Out of reach,
/// what it last read, greyed.
struct CallsSettingsSection: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var setup: CallSetupPurpose?
    @State private var changing = false
    @State private var failure: String?
    @State private var removing = false

    private var store: CallSetupStore { model.callSetup }
    private var away: Bool { model.mac.isOffline || store.demoOffline }

    var body: some View {
        Section {
            if let settings = store.settings {
                rows(settings)
            } else if case .failed(let message) = store.loading {
                LabeledContent("Calls") { Text(away ? "Out of reach" : message).foregroundStyle(.secondary) }
            } else {
                LabeledContent("Calls") { ProgressView() }
            }
        }
        .disabled(away)
        .task(id: model.mac.isOffline) { if !model.mac.isOffline { await store.refresh() } }
        .animation(Motion.smooth(reduceMotion), value: store.settings?.on)
        .callSetup($setup, model: model)
        .confirmationDialog("Remove the OpenAI key from \(model.mac.name)?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove Key", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Dictation and calls stop until you add a key again.")
        }
        #if DEBUG
        .task {
            guard model.isDemo, DemoCallSetup.opensPicker else { return }
            try? await Task.sleep(for: .milliseconds(600))
            setup = .voice
        }
        #endif
    }

    @ViewBuilder private func rows(_ settings: CallSettings) -> some View {
        if settings.hasKey {
            Toggle(isOn: Binding { settings.on } set: { change($0) }) {
                Text("Calls")
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .disabled(changing)
            if settings.on {
                Button { setup = .voice } label: {
                    LabeledContent {
                        HStack(spacing: Space.xs) {
                            Text(settings.voice.capitalized).foregroundStyle(.secondary)
                            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    } label: {
                        Text("Voice").foregroundStyle(Color.primary)
                    }
                }
                .accessibilityValue(settings.voice.capitalized)
                .accessibilityHint("Opens the voices")
                Menu {
                    Button("Replace Key", systemImage: "key") { setup = .replaceKey }
                    Button("Remove Key…", systemImage: "trash", role: .destructive) { removing = true }
                } label: {
                    LabeledContent {
                        HStack(spacing: Space.xs) {
                            Text("Saved").foregroundStyle(.secondary)
                            Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    } label: {
                        Text("OpenAI Key").foregroundStyle(Color.primary)
                    }
                }
                .accessibilityValue("Saved")
            }
        } else {
            LabeledContent("Calls") {
                Button("Set Up") { setup = .setUp }
            }
        }
    }

    private func change(_ on: Bool) {
        guard !changing else { return }
        changing = true
        failure = nil
        Task {
            do { try await store.setOn(on) } catch { failure = on ? CallSetupFlow.message(error) : MacTools.message(error) }
            changing = false
        }
    }

    private func remove() {
        changing = true
        failure = nil
        Task {
            do { try await store.removeKey() } catch ToolError.cancelled {} catch { failure = MacTools.message(error) }
            changing = false
        }
    }
}
