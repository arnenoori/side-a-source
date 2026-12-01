import Foundation
import Observation
import SideAProtocol
import UIKit

/// The one call this phone is on, whichever session's page is showing. Calls run only while the app is on screen: going
/// to the background ends it.
@Observable
final class Calls {
    nonisolated deinit {}

    static let shared = Calls(watchesForeground: true)

    private(set) var current: CallModel?
    /// The call screen is up. Down, the call goes on behind the pill.
    var showing = false

    /// How a call's line comes up. Tests give one of their own.
    @ObservationIgnored var connect: @MainActor (CallModel, AppModel) -> () async -> Result<CallLine, CallEnd> = Calls.line
    /// Said once the app is back in front after a call ended behind it.
    @ObservationIgnored private var notice: String?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(watchesForeground: Bool = false) {
        if watchesForeground { watch() }
    }

    func call(on session: SessionKey, mac: String) -> CallModel? {
        guard let current, current.sessionID == session, current.macID == mac, !current.state.isOver else { return nil }
        return current
    }

    var onCall: Bool { current.map { !$0.state.isOver } ?? false }

    /// Ends any other call first. Nil while dictation holds the microphone.
    @discardableResult
    func start(_ session: SessionKey, on model: AppModel) -> CallModel? {
        if let call = call(on: session, mac: model.macID) {
            showing = true
            return call
        }
        let call = CallModel(sessionID: session, macID: model.macID, model: model)
        guard Microphone.shared.take(.call, for: call) else { return nil }
        current?.end()
        call.onEnd = { [weak self] in self?.ended($0) }
        current = call
        showing = true
        // Auto-Lock would put the app in the background, which ends the call.
        UIApplication.shared.isIdleTimerDisabled = true
        call.dial(connect(call, model))
        return call
    }

    /// The call's Mac left the app (unpaired, or the demo took every Mac's place): the call ends, and its screen, which
    /// has nothing to show it from, closes.
    func macGone(_ macID: String) {
        guard let current, current.macID == macID else { return }
        showing = false
        current.end()
    }

    /// The screen of a call that ended with something to say closes, and the call goes with it.
    func close() {
        if current?.state.isOver == true { current = nil }
        showing = false
    }

    private func ended(_ call: CallModel) {
        Microphone.shared.release(call)
        guard current === call else { return }
        UIApplication.shared.isIdleTimerDisabled = false
        switch call.state.end {
        case .hungUp?:
            current = nil
            showing = false
        case .left?:
            current = nil
            showing = false
            notice = "Call ended"
        default:
            // Up, the screen says why until it is closed.
            guard !showing else { return }
            current = nil
            Pill.show("Call ended")
        }
    }

    private func watch() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.current?.end(.left) }
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let notice = self.notice else { return }
                self.notice = nil
                Pill.show(notice)
            }
        })
    }

    static func line(_ call: CallModel, _ model: AppModel) -> () async -> Result<CallLine, CallEnd> {
        if model.isDemo {
            let demo = DemoCall(session: call.sessionID, model: model, call: call)
            return { .success(CallLine(transport: demo, host: demo)) }
        }
        return { [weak model] in
            guard await CallMicrophone.allowed() else { return .failure(.microphone) }
            guard let model else { return .failure(.hungUp) }
            guard let line = CallLine.live(for: call, on: model) else {
                // The Mac took calls away between the button showing and the tap, or this phone has no link to it.
                return .failure(.trouble(CallTrouble(model.tools.can(.call) ? .unreachable : .callsOff, at: .host, code: "no_line")))
            }
            return .success(line)
        }
    }
}
