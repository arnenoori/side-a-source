import SideACore
import SwiftUI

/// Settings > iPhone > Calls: calling a session from the iPhone, on the OpenAI key Dictation keeps. Without the key the
/// switch is a button that goes to the key field; with it, the voice and what a minute of call costs.
struct CallsSection: View {
    let calls: CallBroker
    let transcription: RemoteTranscription
    var addKey: () -> Void

    private static let voices = LiveCall.voices.sorted()

    var body: some View {
        Section {
            if transcription.hasKey {
                Toggle("Call sessions from iPhone", isOn: Binding(get: { calls.on }, set: { calls.set($0) }))
                if calls.on {
                    Picker("Voice", selection: Binding(get: { calls.voice }, set: { calls.setVoice($0) })) {
                        ForEach(Self.voices, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    LabeledContent("OpenAI price", value: "\(LiveCall.pricePerMinute.formatted(.currency(code: "USD"))) a minute")
                }
            } else {
                LabeledContent("Call sessions from iPhone") {
                    Button("Add OpenAI Key", action: addKey)
                }
            }
        } header: {
            Text("Calls")
        }
        .onAppear { transcription.load() }
    }
}
