import CoreMotion
import Foundation

/// The phone's tilt, as an offset of the orb's light: a few points as the phone leans, eased so a hand's tremor doesn't
/// show, and drifting back to centre over a few seconds, so the way it is held at rest is upright. Device motion needs no
/// permission. Read only while an orb runs with every layer and Reduce Motion off (`CallOrbPacing.tilts`), and stopped
/// when none does.
final class CallOrbTilt {
    nonisolated deinit {}

    static let shared = CallOrbTilt()

    /// The furthest the light moves, in the orb's radii: about eight points on the call screen.
    static let reach = 0.08
    /// Radii of offset for each unit of gravity the phone leans by: a lean of about twenty degrees reaches `reach`.
    static let gain = 0.25
    /// How quickly it follows a lean, and how slowly it forgets one, in seconds.
    static let follow = 0.18
    static let forget = 4.0

    private let manager = CMMotionManager()
    private var users = 0
    private var state = State()
    private var lastRead: TimeInterval = 0

    struct State: Equatable {
        /// How the phone is held at rest, in gravity's x and y.
        var rest: SIMD2<Double>?
        /// The offset shown.
        var offset = SIMD2<Double>.zero
    }

    func start() {
        users += 1
        guard users == 1, manager.isDeviceMotionAvailable else { return }
        manager.deviceMotionUpdateInterval = 1 / 30
        manager.startDeviceMotionUpdates()
    }

    func stop() {
        guard users > 0 else { return }
        users -= 1
        guard users == 0 else { return }
        manager.stopDeviceMotionUpdates()
        state = State()
        lastRead = 0
    }

    /// The offset now, upright in the screen's terms; zero when the screen isn't upright (`portrait`), as it reads only
    /// the phone's own axes. Several orbs reading in one frame see the same offset.
    func offset(at time: TimeInterval, portrait: Bool) -> SIMD2<Double> {
        guard users > 0, portrait, let gravity = manager.deviceMotion?.gravity else { return .zero }
        if time != lastRead {
            state = Self.step(state, gravity: SIMD2(gravity.x, gravity.y), seconds: lastRead == 0 ? 0 : time - lastRead)
            lastRead = time
        }
        return state.offset
    }

    /// One reading folded in: the rest pose drifts toward how it is held now, and the offset eases toward the lean from
    /// it, scaled and held within `reach`.
    static func step(_ state: State, gravity: SIMD2<Double>, seconds: Double) -> State {
        let elapsed = min(max(seconds, 0), 0.25)
        var next = state
        let rest = state.rest ?? gravity
        next.rest = rest + (gravity - rest) * min(1, elapsed / forget)
        let aim = clamped((gravity - rest) * gain)
        next.offset = state.offset + (aim - state.offset) * (1 - exp(-elapsed / follow))
        return next
    }

    static func clamped(_ offset: SIMD2<Double>) -> SIMD2<Double> {
        let length = (offset.x * offset.x + offset.y * offset.y).squareRoot()
        return length > reach ? offset * (reach / length) : offset
    }
}
