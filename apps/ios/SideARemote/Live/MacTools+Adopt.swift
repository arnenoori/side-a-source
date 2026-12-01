import Foundation
import SideAProtocol

/// What the Mac answered to a change from this phone, kept by the engine too: the event that tells of it comes a moment
/// later, and each state the engine publishes meanwhile would otherwise put the old value back on screen.
extension MacTools {
    func adopted(_ state: AutopilotState) async -> AutopilotState {
        if let engine = try? connection().engine { await engine.adoptAutopilot(state) }
        return state
    }

    /// A notice dealt with here (its folder trusted, or its dialog already gone) leaves the engine's state as well.
    func dismissedAtEngine(_ name: String) async {
        if let engine = try? connection().engine { await engine.dismissAttention(name) }
    }
}
