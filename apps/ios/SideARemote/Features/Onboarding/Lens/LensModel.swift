import CoreGraphics
import Foundation
import Observation
import SwiftUI

/// The state behind the lens: the code the camera locked onto, the beat the corners hold on it, the frozen frame, and
/// the run that follows.
@Observable
final class LensModel {
    nonisolated deinit {}

    /// The lens around the code, in window points, while it's on the code.
    private(set) var code: CGRect?
    private(set) var holding = false
    /// The camera stopped on its last frame.
    private(set) var frozen = false
    private(set) var run: PairingRun?
    /// A code given up on (Cancel, Doesn't Match, Scan Again) isn't taken again until the camera has lost it, or the
    /// lens would snap straight back onto it.
    private(set) var spent: String?
    @ObservationIgnored private var codeID: UUID?
    @ObservationIgnored private var payload: String?
    @ObservationIgnored private var hold: Task<Void, Never>?
    @ObservationIgnored private var handedOver = false
    @ObservationIgnored let haptics = LensHaptics()

    var stage: LensStage { LensStage(locked: code != nil, holding: holding, phase: run?.phase) }

    func lock(_ rect: CGRect, id: UUID, payload: String) {
        code = rect
        codeID = id
        self.payload = payload
        holding = true
        hold?.cancel()
        hold = Task { [weak self] in
            try? await Task.sleep(for: LensMotion.hold)
            guard !Task.isCancelled, let self else { return }
            #if DEBUG
            if PairingDemo.stop == .locked { return }
            #endif
            holding = false
            if run != nil { frozen = true }
        }
    }

    /// The camera tracks the code while the corners hold on it.
    func follow(_ rect: CGRect, id: UUID) {
        guard id == codeID, !frozen, rect != code else { return }
        code = rect
    }

    func lost(_ payload: String) {
        if payload == spent { spent = nil }
    }

    /// Starts `run` on the locked code (or with none, from a link). The camera freezes once the corners have held.
    func begin(_ run: PairingRun, replacing old: PairedMac?) {
        self.run = run
        handedOver = false
        if !holding, code != nil { frozen = true }
        run.start(replacing: old)
    }

    /// Back to the viewfinder from wherever the lens is: the run is cancelled and the camera runs again.
    func release() {
        hold?.cancel()
        hold = nil
        run?.cancel()
        run = nil
        spent = payload
        payload = nil
        code = nil
        codeID = nil
        holding = false
        frozen = false
        haptics.cancel()
    }

    /// The pairing the run saved, once, to `commit`: the flow's end, a Cancel and a dismissal each hand it over, whichever
    /// comes first, so a Mac already in the keychain is in the app too. The beat on "Connected" and the accent step are
    /// presentation only.
    func handOver(_ commit: (PairedMac) -> Void) {
        guard !handedOver, case .paired(let mac)? = run?.phase else { return }
        handedOver = true
        commit(mac)
    }

    /// Ends the flow from wherever the lens is: what the run saved is handed over, then `release`.
    func close(_ commit: (PairedMac) -> Void) {
        handOver(commit)
        release()
    }

    /// The haptic, and what VoiceOver hears, as the lens moves from `old` to `new`.
    func react(from old: LensStage, to new: LensStage, motion: Bool) {
        haptics.prepare(after: new)
        if let haptic = LensHaptic.on(from: old, to: new) {
            haptics.play(haptic, after: motion ? haptic.beat : .zero)
        }
        if let text = new.announcement(mac: run?.macName ?? "", host: run?.host ?? .macos) {
            AccessibilityNotification.Announcement(text).post()
        }
    }
}
