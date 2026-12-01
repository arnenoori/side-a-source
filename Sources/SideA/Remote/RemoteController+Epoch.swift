import Foundation

extension RemoteController {
    nonisolated static func freshEpoch() -> String { String(UInt64.random(in: 1...UInt64.max), radix: 16) }

    /// A new epoch for a new server, which every hub made with it then shares.
    func renewEpoch() -> String {
        epoch = Self.freshEpoch()
        return epoch
    }
}
