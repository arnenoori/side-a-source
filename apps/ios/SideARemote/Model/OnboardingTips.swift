import Foundation
import Observation
import SideARemoteShared
import SwiftUI

/// Default delivery mode when sending a message to a session that is actively working and offers both Steer Now and Queue.
enum WorkingDeliveryDefault: String, CaseIterable, Identifiable, Hashable {
    case steerNow
    case queue

    var id: String { rawValue }

    var title: String {
        switch self {
        case .steerNow: "Steer Now"
        case .queue: "Queue"
        }
    }

    static let key = "composer.workingDeliveryDefault"
}

extension Delivery {
    /// True only when the session offers both an immediate Steer Now option and Queue (`.afterTurn`).
    static func offersQueueChoice(_ offered: [Delivery]) -> Bool {
        offered.contains(.afterTurn) && offered.contains { $0 == .steer || $0 == .nextStep }
    }
}

/// Lightweight, one-time contextual tips that introduce controls in place without interrupting the flow.
enum OnboardingTip: String, CaseIterable, Hashable {
    /// Shown above the composer on a working session that offers both Steer Now and Queue.
    case queueDefault
    /// Shown in the Computers drawer when 2+ computers are paired and none has a name, label or color of its own yet.
    case labelComputers

    var storageKey: String { "tip.dismissed.\(rawValue)" }

    /// Pure visibility rule for the Queue-as-default composer tip.
    static func showsQueueDefault(
        hasSuggestion: Bool,
        stripShown: Bool,
        disconnected: Bool,
        disabled: Bool,
        editing: Bool,
        deliveries: [Delivery],
        workingDelivery: WorkingDeliveryDefault,
        dismissed: Bool
    ) -> Bool {
        !hasSuggestion && !stripShown && !disconnected && !disabled && !editing
            && Delivery.offersQueueChoice(deliveries)
            && workingDelivery == .steerNow && !dismissed
    }
}

/// Persisted state for progressive onboarding tips and the working-session delivery default.
/// In `--demo` mode (or tests with `persist: false`), changes stay in memory and never write to shared storage.
@MainActor @Observable
final class OnboardingTipState {
    nonisolated deinit {}

    private let defaults: UserDefaults
    private let persist: Bool

    private(set) var workingDelivery: WorkingDeliveryDefault
    private(set) var dismissed: Set<OnboardingTip>

    init(defaults: UserDefaults = SharedStorage.defaults, persist: Bool = true) {
        self.defaults = defaults
        self.persist = persist
        if persist {
            let saved = defaults.string(forKey: WorkingDeliveryDefault.key).flatMap(WorkingDeliveryDefault.init(rawValue:))
            workingDelivery = saved ?? .steerNow
            dismissed = Set(OnboardingTip.allCases.filter { defaults.bool(forKey: $0.storageKey) })
        } else {
            workingDelivery = .steerNow
            dismissed = []
        }
    }

    func isDismissed(_ tip: OnboardingTip) -> Bool {
        dismissed.contains(tip)
    }

    func dismiss(_ tip: OnboardingTip) {
        guard dismissed.insert(tip).inserted else { return }
        if persist { defaults.set(true, forKey: tip.storageKey) }
    }

    func setWorkingDelivery(_ value: WorkingDeliveryDefault) {
        workingDelivery = value
        if persist { defaults.set(value.rawValue, forKey: WorkingDeliveryDefault.key) }
        dismiss(.queueDefault)
    }
}

/// Compact Apple-native glass prompt placed directly above a control (e.g., composer or computer cards).
struct InlineTipBanner: View {
    let symbol: String
    let title: String
    let actionTitle: String
    let onAction: () -> Void
    let onDismiss: () -> Void

    @Environment(\.accent) private var accent
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                // Beside the button there is no room left for a letter of the title.
                VStack(alignment: .leading, spacing: Space.xs) {
                    HStack(alignment: .top, spacing: Space.s) {
                        words.lineLimit(nil)
                        Spacer(minLength: Space.xxs)
                        dismiss
                    }
                    action
                }
            } else {
                HStack(spacing: Space.s) {
                    Image(systemName: symbol)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(accent.color)
                        .accessibilityHidden(true)
                    words.lineLimit(2).layoutPriority(1)
                    Spacer(minLength: Space.xxs)
                    action
                    dismiss
                }
            }
        }
        .padding(.leading, Space.m)
        .padding(.trailing, Space.xs)
        .padding(.vertical, Space.xs)
        .glassEffect(.regular, in: .rect(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var words: some View {
        Text(title)
            .font(.footnote.weight(.medium))
            .foregroundStyle(.primary)
    }

    private var action: some View {
        Button(actionTitle, action: onAction)
            .font(.footnote.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .fixedSize()
    }

    private var dismiss: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss tip")
    }
}
