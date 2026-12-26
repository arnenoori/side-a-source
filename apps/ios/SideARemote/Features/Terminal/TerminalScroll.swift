import SideAProtocol
import UIKit

/// Turns the distance a finger moved into wheel steps. The first step up makes tmux show its history, or goes to a program that
/// asked for the mouse. Only the computer's answer tells which, so the distance waits for it.
nonisolated struct WheelSteps {
    enum Target: Equatable {
        case unknown
        case asked(Date)
        case history(showing: Bool)
        case program
    }

    private(set) var target = Target.unknown
    /// Rows still to go; up into the history is positive.
    private var rest = 0.0

    static let answer: TimeInterval = 0.4
    /// tmux moves its history five lines for a plain step.
    static let coarse = 5
    /// What a program gets at once. The rest of a hard fling is dropped rather than played back after the finger is done.
    static let burst = 3

    var waiting: Bool { if case .asked = target { rest >= 1 } else { false } }

    /// A new touch. `showing` is what the computer last said about its history.
    mutating func begin(showing: Bool) {
        rest = 0
        // "No history" is also what the computer says of a program that takes the mouse, so it doesn't settle where the steps go.
        if showing { target = .history(showing: true) } else if target != .program { target = .unknown }
    }

    mutating func mode(showing: Bool) {
        target = .history(showing: showing)
        if !showing { rest = 0 }
    }

    mutating func move(rows: Double, column: Int, row: Int, now: Date = .now) -> [UInt8] {
        rest += rows
        func steps(_ count: Int, fine: Bool = false) -> [UInt8] {
            (0..<abs(count)).flatMap { _ in TermMouse.wheel(up: count > 0, fine: fine, column: column, row: row) }
        }
        if case .asked(let since) = target, now.timeIntervalSince(since) >= Self.answer {
            target = .program
            rest -= 1
        }
        switch target {
        case .unknown where rest >= 1:
            target = .asked(now)
            return steps(1)
        case .unknown, .program:
            let count = min(Self.burst, max(-Self.burst, Int(rest)))
            rest = abs(rest) > Double(Self.burst) ? 0 : rest - Double(count)
            return steps(count)
        case .asked:
            return []
        case .history(false):
            guard rest >= 1 else {
                rest = max(0, rest)
                return []
            }
            target = .history(showing: true)
            return steps(1) + move(rows: 0, column: column, row: row, now: now)
        case .history(true):
            let whole = Int(rest)
            guard abs(whole) >= Self.coarse else {
                rest -= Double(whole)
                return steps(whole, fine: true)
            }
            let jumps = whole / Self.coarse
            rest -= Double(jumps * Self.coarse)
            return steps(jumps)
        }
    }
}

/// What a scroll view does after the finger lifts.
nonisolated struct Fling {
    /// Points a second.
    private(set) var velocity: Double
    /// `UIScrollView.DecelerationRate.normal`, a millisecond.
    private static let rate = 0.998

    var ended: Bool { abs(velocity) < 20 }

    init(velocity: Double) { self.velocity = velocity }

    mutating func distance(after seconds: Double) -> Double {
        let left = velocity * pow(Self.rate, seconds * 1000)
        defer { velocity = left }
        return (velocity - left) / (-1000 * log(Self.rate))
    }
}

/// One finger, a trackpad or VoiceOver's three fingers scroll what's on the computer.
@MainActor
final class TerminalScroller: NSObject, UIGestureRecognizerDelegate {
    nonisolated deinit {}

    private weak var view: PhoneTerminalView?
    private let terminal: TerminalModel
    private var steps = WheelSteps()
    private var fling: Fling?
    private var dragging = false
    private var points = 0.0
    private var place = CGPoint.zero
    private var link: CADisplayLink?

    init(view: PhoneTerminalView, terminal: TerminalModel) {
        self.view = view; self.terminal = terminal
        super.init()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.allowedScrollTypesMask = .all
        pan.delegate = self
        view.addGestureRecognizer(pan)
        view.page = { [weak self] up in self?.page(up: up) ?? false }
        terminal.modeChanged = { [weak self] showing in
            guard let self else { return }
            steps.mode(showing: showing)
            if !showing { fling = nil }
        }
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // A finger put down catches the page, as in any list.
        fling = nil
        return true
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let view, terminal.canScroll, !view.hasActiveSelection, let pan = gesture as? UIPanGestureRecognizer else { return false }
        let speed = pan.velocity(in: view)
        return abs(speed.y) > abs(speed.x)
    }

    /// The library's own drag runs beside it: it selects text, and the wheel steps it writes are dropped.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func pan(_ gesture: UIPanGestureRecognizer) {
        guard let view else { return }
        switch gesture.state {
        case .began:
            begin(at: gesture.location(in: view))
            dragging = true
            fallthrough
        case .changed:
            points += gesture.translation(in: view).y
            gesture.setTranslation(.zero, in: view)
        case .ended:
            dragging = false
            fling = Fling(velocity: gesture.velocity(in: view).y)
        default:
            dragging = false
        }
    }

    private func page(up: Bool) -> Bool {
        guard let view, terminal.canScroll else { return false }
        begin(at: CGPoint(x: view.bounds.midX, y: view.bounds.midY))
        points = Double(max(1, view.terminalDimensions.rows - 1)) * rowHeight * (up ? 1 : -1)
        return true
    }

    private var rowHeight: Double {
        guard let view else { return 16 }
        return max(1, view.getOptimalFrameSize().height / Double(max(1, view.terminalDimensions.rows)))
    }

    private func begin(at point: CGPoint) {
        steps.begin(showing: terminal.copyMode)
        fling = nil
        points = 0
        place = point
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        // Rows come back over the network one screen at a time; more steps a second only queue up there.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let view, terminal.canScroll else { return stop() }
        if var fling {
            points += fling.distance(after: link.targetTimestamp - link.timestamp)
            self.fling = fling.ended ? nil : fling
        }
        let grid = view.terminalDimensions
        let column = Int(place.x / max(1, view.bounds.width / Double(max(1, grid.cols)))) + 1
        let row = Int(place.y / rowHeight) + 1
        terminal.scroll(steps.move(rows: points / rowHeight, column: min(grid.cols, max(1, column)), row: min(grid.rows, max(1, row))))
        points = 0
        if !dragging, fling == nil, !steps.waiting { stop() }
    }

    /// The display link holds its target, so the view's end has to come through here.
    func stop() {
        link?.invalidate()
        link = nil
        fling = nil
        dragging = false
    }
}
