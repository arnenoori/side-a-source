import Foundation

/// When the orb draws, how often, and how much of it: worked out from the call and the phone alone, so it is tested
/// without drawing.
struct CallOrbPacing: Equatable {
    /// Frames come on their own; otherwise it draws once each time what it shows changes.
    var running: Bool
    var framesPerSecond: Double
    /// Every layer. In Low Power Mode, or when the phone runs hot, the cloud's finest wisps are left out.
    var full: Bool
    /// The light inside moves a little as the phone tilts.
    var tilts: Bool

    /// `settled`: a still look's morph has finished. `onScreen`: not scrolled out of sight. `hot`: see `hot(_:)`.
    init(look: CallOrbLook, reduceMotion: Bool, active: Bool, settled: Bool, onScreen: Bool, lowPower: Bool, hot: Bool) {
        let spare = lowPower || hot
        running = !reduceMotion && active && onScreen && !(look.still && settled)
        framesPerSecond = CallOrb.framesPerSecond(look, lowPower: spare)
        full = !spare
        tilts = running && !spare
        #if DEBUG
        if CallOrbDebug.cycling, active, onScreen, !reduceMotion {
            running = true
            framesPerSecond = spare ? CallOrb.calmRate : CallOrb.briskRate
        }
        #endif
    }

    /// Serious or critical: the phone is shedding work to cool down.
    static func hot(_ state: ProcessInfo.ThermalState) -> Bool { state == .serious || state == .critical }
}

/// What draws the orb.
enum CallOrbPath: Equatable {
    case shader, canvas

    /// The shader once it has compiled; the canvas before then, if it never does, and when a debug flag asks for it.
    static func choose(_ stage: CallOrbGPU.Stage, canvasAsked: Bool) -> CallOrbPath {
        stage == .ready && !canvasAsked ? .shader : .canvas
    }
}
