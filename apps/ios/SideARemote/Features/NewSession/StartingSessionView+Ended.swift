import SideAProtocol

extension AppModel {
    /// A started session that ended before it took its first turn: its prompt comes back to the session it was handed off
    /// from, ahead of anything typed there since rather than lost for it.
    func startEnded(_ name: String, giveBackTo: SessionKey?) {
        sessions.endLaunch(name)
        transcripts.dropFirstPrompt(name, giveBackTo: giveBackTo)
        guard let giveBackTo, let message = handoffs.move(giveBackTo, .ended(name: name)) else { return }
        transcripts.restoreJoining(message, in: giveBackTo)
        transcripts.notice("It ended before it took this.", in: giveBackTo)
    }
}
