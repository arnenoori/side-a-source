import Foundation
import SideACore

/// Follow-ups a call's hands-free grant queued (docs/remote/call.md). The reply was signed by the unlock key, and that is
/// what the queue records and saves; the grant stands in for Face ID only while it holds, so one still queued when the
/// grant or its call ends, or the Mac restarts, is dropped as outranked and the phone gets it back unsent.
extension Island {
    /// What a queued follow-up's sender has proven now.
    func proven(_ origin: QueuedFollowUp.Origin, _ session: String) -> ConfirmProof {
        guard let call = origin.grantCall, store?.remote.calls.grantHolds(call, session: session, device: origin.device) == true else { return origin.proven }
        return .biometric
    }

    /// The grant of this call ended: what it queued keeps only what was signed.
    func ungrant(_ callID: String) {
        queued = queued.mapValues { items in
            items.map { item in
                guard case .waiting(let text, var origin?) = item, origin.grantCall == callID else { return item }
                origin.grantCall = nil
                return .waiting(text, from: origin)
            }
        }
    }
}
