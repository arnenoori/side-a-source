import Foundation
import SideAProtocol

extension SyncEngine {
    /// An event frame's JSON: a text frame as it is, a binary one gunzipped (capability `gzip`).
    static func frameText(_ message: SocketMessage) -> String? {
        switch message {
        case .text(let text): return text
        case .data(let packed): return Gzip.decompress(packed, limit: 4 << 20).map { String(decoding: $0, as: UTF8.self) }
        }
    }

    /// A frame the Mac sent to this device alone, outside the sequence: a call's state, which `ServerEvent` reads as
    /// unknown. It goes out with the state and moves nothing else; one that doesn't decode is dropped like any unknown event.
    func direct(_ text: String) -> Next? {
        guard let frame = CallUpdateFrame(frame: Data(text.utf8)) else { return nil }
        stored.call = frame.data
        publish()
        return nil
    }
}
