import SwiftUI

/// Dictation's place in Settings > iPhone. Dictation and Calls go through the same OpenAI key and share one block,
/// `DictationCallsSection`, which `CallsSection` draws because it is given both models; this draws nothing, so that the
/// block appears once, where `RemoteSettings` places the two.
struct TranscriptionSection: View {
    var transcription: RemoteTranscription
    /// Kept for `RemoteSettings`' call. Nothing sends the cursor to the key from another section any more: Calls is a
    /// switch, disabled until a key is added, beside the key's own row.
    @Binding var keyFocus: Bool

    var body: some View { EmptyView() }
}
