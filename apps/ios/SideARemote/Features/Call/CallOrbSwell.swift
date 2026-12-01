import Foundation

/// A voice's level as the orb swells with it, whatever it is fed: up in about 60 ms, down in about 250, so it breathes
/// with the speech rather than flickering with each syllable, and never more than a little in one frame, so a level
/// that jumps, or a frame that comes late, can't make it pop.
struct CallOrbSwell: Equatable {
    static let attack = 0.06
    static let release = 0.25
    /// The most it moves in one frame, as a share of all the way: under 2 % of the orb's radius.
    static let step = 0.12
    /// A frame later than this counts as this late: after a stall it carries on rather than catching up at once.
    static let longest = 1.0 / 30

    private(set) var value = 0.0

    mutating func follow(_ level: Double, for seconds: Double) {
        let elapsed = min(max(seconds, 0), Self.longest)
        guard elapsed > 0 else { return }
        let lag = level > value ? Self.attack : Self.release
        let eased = value + (level - value) * (1 - exp(-elapsed / lag))
        value = min(value + Self.step, max(value - Self.step, eased))
    }
}
