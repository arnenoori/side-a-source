import UIKit

/// The pairing flow's haptics, from generators made and prepared before each is due, so it lands on its frame. The
/// system's haptics setting governs them, and none plays while the app isn't in front.
final class LensHaptics {
    nonisolated deinit {}

    private let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private let light = UIImpactFeedbackGenerator(style: .light)
    private let notice = UINotificationFeedbackGenerator()
    private let selection = UISelectionFeedbackGenerator()
    private var pending: Task<Void, Never>?

    /// Readies what can play next from `stage`. A prepared generator stays ready for a few seconds, so this runs on
    /// every move, and the countdown readies the warning just before it.
    func prepare(after stage: LensStage) {
        switch stage.kind {
        case .scanning: rigid.prepare()
        case .locked, .reaching, .sending: light.prepare(); notice.prepare()
        case .comparing: notice.prepare(); rigid.prepare()
        case .failed: light.prepare()
        case .paired: break
        }
    }

    func prepareWarning() { selection.prepare() }

    func play(_ haptic: LensHaptic, after delay: Duration = .zero) {
        pending?.cancel()
        guard delay > .zero else { return fire(haptic) }
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.fire(haptic)
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }

    private func fire(_ haptic: LensHaptic) {
        guard UIApplication.shared.applicationState == .active else { return }
        switch haptic {
        case .lock, .declined: rigid.impactOccurred()
        case .answered: light.impactOccurred(intensity: 0.5)
        case .code, .retry: light.impactOccurred()
        case .tenSeconds: selection.selectionChanged()
        case .paired: notice.notificationOccurred(.success)
        case .failed: notice.notificationOccurred(.error)
        }
    }
}
