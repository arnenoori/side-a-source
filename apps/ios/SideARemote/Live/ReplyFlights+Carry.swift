import Foundation
import SideAProtocol
import SideARemoteKit

extension ReplyFlights {
    /// Interrupt and Send's reply follows what its stop took back, as one prompt: its flight keeps when, for a relaunch.
    func noteCarry(turn: String, in session: SessionKey, since: Date) {
        for (item, flight) in flights where flight.turn == turn && flight.session == session && flight.carryAt == nil {
            var carrying = flight
            carrying.carryAt = since.timeIntervalSince1970
            setFlight(carrying, item: item)
        }
        model?.transcripts.noteCarry(turn, since: since, in: session)
    }
}
