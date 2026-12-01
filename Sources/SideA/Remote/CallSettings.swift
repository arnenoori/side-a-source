import SwiftUI

/// Settings > iPhone > Dictation and Calls, where `RemoteSettings` places Calls: calls go through the OpenAI key Dictation
/// keeps, so the two are one block (`DictationCallsSection`).
struct CallsSection: View {
    let calls: CallBroker
    let transcription: RemoteTranscription

    var body: some View { DictationCallsSection(transcription: transcription, calls: calls) }
}
