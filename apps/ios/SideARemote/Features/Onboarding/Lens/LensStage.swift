import CoreGraphics
import Foundation
import SideAProtocol

/// Where the pairing flow's one object stands. The viewfinder's corners snap onto the code, then the same shape is the
/// ring while the Mac is reached, the code to compare, and the check or the warning.
enum LensStage: Equatable {
    case scanning
    /// On a code the camera found, before the run shows.
    case locked
    /// Saying hello to the Mac: the ring orbits.
    case reaching
    /// The Mac answered and the code is on its way: the ring closes.
    case sending
    case comparing(code: String, deadline: Date)
    case paired
    case failed(PairingFailure)

    /// `holding` keeps the lens on the code a beat after it locks, whatever the run has done meanwhile.
    init(locked: Bool, holding: Bool, phase: PairingRun.Phase?) {
        guard !holding, let phase else {
            self = locked ? .locked : .scanning
            return
        }
        switch phase {
        case .running(.reaching): self = .reaching
        case .running: self = .sending
        case .comparing(let code, let deadline): self = .comparing(code: code, deadline: deadline)
        case .paired: self = .paired
        case .failed(let failure): self = .failed(failure)
        }
    }

    enum Kind: String, Hashable {
        case scanning, locked, reaching, sending, comparing, paired, failed
    }

    var kind: Kind {
        switch self {
        case .scanning: .scanning
        case .locked: .locked
        case .reaching: .reaching
        case .sending: .sending
        case .comparing: .comparing
        case .paired: .paired
        case .failed: .failed
        }
    }

    /// Still aiming the camera: the corners show and the surround is dimmed.
    var aims: Bool { kind == .scanning || kind == .locked }

    /// What VoiceOver hears as the object changes.
    func announcement(mac: String, host: HostOS) -> String? {
        switch self {
        case .scanning, .sending: nil
        case .locked: "Code found."
        case .reaching: "Connecting to \(mac)."
        case .comparing(let code, _): "\(LensCopy.question(host, mac)) \(LensCopy.spelled(code)). \(LensCopy.confirm(host, mac))"
        case .paired: "Connected to \(mac)."
        case .failed(let failure): "\(failure.title) \(failure.primary.title)."
        }
    }
}

enum LensCopy {
    /// `hosts`: the computers already paired. Linux and Windows have no Side A window: `sidead pair` shows the code there.
    static func hint(_ hosts: [HostOS]) -> String {
        "Scan the code in Side A › Settings › iPhone\(hosts.allSatisfy(\.isMac) ? "" : ", or the one “sidead pair” shows")."
    }

    static func question(_ host: HostOS, _ mac: String) -> String { "Does \(host.your(mac)) show this code?" }

    static func confirm(_ host: HostOS, _ mac: String) -> String {
        host.isMac ? "Then click Pair on your Mac." : "Then confirm on \(host.the(mac))."
    }

    /// "0 3 5 2 2 3", so VoiceOver reads digits rather than a number.
    static func spelled(_ code: String) -> String { code.filter(\.isNumber).map(String.init).joined(separator: " ") }

    static let notACode = "That isn't a Side A pairing code."
    static let notALink = "That isn't a Side A pairing link."
}

/// The haptic each moment plays. Paired only follows a pairing in the keychain (`PairingRun.keep`); the scan plays
/// the lock, never success.
enum LensHaptic: Equatable {
    case lock, answered, code, tenSeconds, paired, failed, declined, retry

    static func on(from old: LensStage, to new: LensStage) -> Self? {
        guard old.kind != new.kind else { return nil }
        switch new.kind {
        case .locked: return old.kind == .scanning ? .lock : nil
        case .sending: return old.kind == .reaching || old.kind == .locked ? .answered : nil
        case .comparing: return .code
        case .paired: return .paired
        case .failed: return .failed
        case .scanning, .reaching: return nil
        }
    }

    static func on(_ action: PairingFailure.Action) -> Self? { action == .tryAgain ? .retry : nil }

    /// How long after the stage changes it lands: with the check as it starts to draw, and with the shake.
    var beat: Duration {
        switch self {
        case .paired: .seconds(LensMotion.checkDelay)
        case .failed: .seconds(LensMotion.shakeDelay)
        default: .zero
        }
    }
}

enum LensMotion {
    static let hold: Duration = .milliseconds(560)
    /// The check starts to draw, and the shape to shake, this long after the stage changes.
    static let checkDelay: TimeInterval = 0.14
    static let shakeDelay: TimeInterval = 0.12
    /// The ring turns once in this long while the Mac is reached.
    static let orbit: TimeInterval = 1.1
    /// The share of the ring that orbits.
    static let arc = 0.18
}

/// The lens's shapes, in points.
enum LensGeometry {
    static let viewfinder: CGFloat = 250
    static let viewfinderRadius: CGFloat = 32
    static let lockRadius: CGFloat = 24
    static let lockPadding: CGFloat = 10
    /// A code far away still gets corners that read as corners.
    static let smallestLock: CGFloat = 96
    static let disc: CGFloat = 132
    static let corner: CGFloat = 38

    /// The lens around a code: the box around its four corners, padded, no smaller than `smallestLock`, and inside
    /// `bounds`. All in the same space, window points from the camera.
    static func lock(_ corners: [CGPoint], in bounds: CGRect) -> CGRect? {
        guard !corners.isEmpty, !bounds.isEmpty else { return nil }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        var box = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).insetBy(dx: -lockPadding, dy: -lockPadding)
        box = box.insetBy(dx: -max(0, smallestLock - box.width) / 2, dy: -max(0, smallestLock - box.height) / 2)
        box.size = CGSize(width: min(box.width, bounds.width), height: min(box.height, bounds.height))
        box.origin.x = min(max(box.minX, bounds.minX), bounds.maxX - box.width)
        box.origin.y = min(max(box.minY, bounds.minY), bounds.maxY - box.height)
        return box
    }

    static func radius(_ stage: LensStage) -> CGFloat {
        switch stage.kind {
        case .scanning: viewfinderRadius
        case .locked: lockRadius
        case .reaching, .sending, .failed: 34
        case .comparing: 30
        case .paired: disc / 2
        }
    }
}

/// The time the Mac gives to compare the codes, from when the code showed to its deadline.
struct ConfirmWindow: Equatable {
    static let warning = 10

    let start: Date
    let deadline: Date

    /// Whole seconds left, rounded up as the countdown shows them. A timeline tick lands on a whole second before the
    /// deadline, so the date sum can sit a hair past it.
    func left(at now: Date) -> Int { max(0, Int((deadline.timeIntervalSince(now) - 0.001).rounded(.up))) }

    /// What's left of the border at `date`: 1 when the code shows, 0 at the deadline.
    func fraction(at date: Date) -> Double {
        let total = deadline.timeIntervalSince(start)
        guard total > 0 else { return 0 }
        return min(1, max(0, deadline.timeIntervalSince(date) / total))
    }

    /// The ticks fall on whole seconds before the deadline, so the count and the border change together.
    var firstTick: Date { deadline.addingTimeInterval(-deadline.timeIntervalSince(start).rounded(.up)) }

    func low(at now: Date) -> Bool { left(at: now) <= Self.warning }

    /// The one tick at `warning` seconds left; a window that starts inside it never crosses it.
    static func warns(from old: Int, to new: Int) -> Bool { old > warning && new <= warning && new > 0 }
}
