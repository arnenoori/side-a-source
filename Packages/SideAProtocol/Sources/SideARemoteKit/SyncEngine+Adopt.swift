import Foundation
import SideAProtocol

/// What this phone changed and the Mac confirmed, written into the state at once. The Mac tells every phone of the change
/// by an event a moment later; until then each state published would put back what was there before.
extension SyncEngine {
    /// The phone dealt with a hosted session's notice (trusted its folder, or found the dialog already gone).
    public func dismissAttention(_ name: String) {
        guard stored.attention[name] != nil else { return }
        stored.attention[name] = nil
        publish()
    }

    /// The Mac's answer to an Autopilot change: its `autopilot.update` follows about a second later.
    public func adoptAutopilot(_ autopilot: AutopilotState) {
        guard stored.autopilot != autopilot else { return }
        stored.autopilot = autopilot
        publish()
    }
}
