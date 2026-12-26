import Foundation
import SideAProtocol

extension AccountStore {
    /// The bridge's `swap`. Once it has written its journal, a trade it couldn't finish is finished by the next bridge run,
    /// which a read of the logins in use is: so a failure counts only when, read again, the slot doesn't hold `to`.
    /// Otherwise Autopilot would say the move failed, and it would complete unrecorded a moment later.
    func bridgeSwap(_ slot: String, _ to: String, share: Bool) async throws {
        guard config.accounts.contains(where: { $0.id == to && $0.provider == .claude }) else {
            throw BridgeFailure(message: "Autopilot trades Claude Code logins only.")
        }
        do {
            _ = try await bridgeOutput(["swap", slot, to] + (share ? ["--share"] : []) + swapFolders(slot, to), timeout: 90)
        } catch {
            guard await refreshActive(), busyLogins?[slot] == to else { throw error }
        }
    }
}
