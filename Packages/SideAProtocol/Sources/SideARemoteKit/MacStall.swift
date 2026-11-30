import Foundation
import SideAProtocol

/// What a Mac with `ping` has said about being stuck, as every request a client makes hears it: a 503 `busy` or a ping
/// carrying `stall` says it is up but stuck, and any other answer from it, or a ping without one, says it runs again.
/// Shared by a client and its copies on other addresses, so the engine sees what the app's own calls heard.
public final class MacStall: @unchecked Sendable {
    public enum Heard: Sendable, Equatable {
        case stuck(Stall, retryAfter: Double?)
        /// The Mac answered: it runs.
        case running
        /// Even `ping` went unanswered, so whether it is stuck is no longer known.
        case unknown
    }

    private let lock = NSLock()
    private var _stall: Stall?
    private var _retryAfter: Double?
    private var _endedRunning = false
    private var _watching = false
    private var _changed: (@Sendable () -> Void)?

    public init() {}

    /// Nil while nothing says the Mac is stuck.
    public var stall: Stall? { lock.withLock { _stall } }
    /// The Mac's `Retry-After` with its latest `busy`.
    var retryAfter: Double? { lock.withLock { _retryAfter } }
    /// The last stall ended with an answer from the Mac, rather than with nothing heard at all.
    var endedRunning: Bool { lock.withLock { _endedRunning } }
    /// Runs on every change, from whichever request heard it.
    var changed: (@Sendable () -> Void)? {
        get { lock.withLock { _changed } }
        set { lock.withLock { _changed = newValue } }
    }

    func heard(_ heard: Heard) {
        let changed = lock.withLock { () -> (@Sendable () -> Void)? in
            let before = _stall
            switch heard {
            case .stuck(let stall, let retryAfter):
                _stall = stall
                if let retryAfter { _retryAfter = retryAfter }
            case .running, .unknown:
                guard _stall != nil else { return nil }
                _stall = nil
                _endedRunning = heard == .running
            }
            return _stall == before ? nil : _changed
        }
        changed?()
    }

    /// The one watch that pings until the stall ends; false while another runs.
    func claimWatch() -> Bool {
        lock.withLock {
            guard !_watching else { return false }
            _watching = true
            return true
        }
    }

    func releaseWatch() { lock.withLock { _watching = false } }
}

extension Stall {
    /// From a 503 `busy`'s details.
    init(busy error: APIError) {
        self.init(what: Part(rawValue: error.details?["what"] ?? Part.main.rawValue), seconds: Int(error.details?["seconds"] ?? "") ?? 0)
    }
}
