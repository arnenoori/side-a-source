import Foundation
import SideAProtocol

extension CallBroker {
    /// The phone's word that a call stopped before it asked to start one, or after it did but before the audio came up:
    /// one line, with the step and a short code. The code is cut to what `CallStartFailure.plain` keeps again here, since
    /// a phone's body is only what it says it is.
    func noteFailedStart(_ sessionID: SessionKey, _ failure: CallStartFailure, device: String) {
        let code = failure.code.flatMap(CallStartFailure.plain) ?? "no code"
        let stage = CallStartFailure.plain(failure.stage.rawValue) ?? "unknown"
        log("call couldn't start on the phone at \(stage) (\(code)) for session \(sessionID.prefix(8)), device \(device.prefix(6))")
    }
}
