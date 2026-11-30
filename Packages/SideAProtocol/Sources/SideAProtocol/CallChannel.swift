import Foundation

/// The phone's WebRTC data channel on a call. The Mac's Live session (`LiveCall` in SideACore) lets it send only the mute
/// events and hear only enough for captions and the call screen; its tests hold both lists to these names, so the phone's
/// page and the Mac's session can't drift apart.
public enum CallChannel {
    /// Made before the offer, so the offer carries it.
    public static let label = "oai-events"

    /// What the phone may send.
    public static let mute = "session.input_audio.mute"
    public static let unmute = "session.input_audio.unmute"

    /// What the phone reads: your words, the voice's words, and the end.
    public static let heard = "session.input_transcript.delta"
    public static let said = "session.output_transcript.delta"
    public static let closed = "session.closed"
}
