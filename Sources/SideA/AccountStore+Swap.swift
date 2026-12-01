import Foundation

extension AccountStore {
    /// The bridge's `swap`. Once it has written its journal, a trade it couldn't finish is finished by the next bridge run,
    /// which a read of the logins in use is: so a failure counts only when, read again, the slot doesn't hold `to`.
    /// Otherwise Autopilot would say the move failed, and it would complete unrecorded a moment later.
    func bridgeSwap(_ slot: String, _ to: String, share: Bool) async throws {
        do {
            _ = try await bridgeOutput(["swap", slot, to] + (share ? ["--share"] : []), timeout: 90)
        } catch {
            guard await refreshActive(), busyLogins?[slot] == to else { throw error }
        }
    }
}
