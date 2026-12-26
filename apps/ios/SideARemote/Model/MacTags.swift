import SideAProtocol
import SideARemoteShared
import SwiftUI
import UIKit

/// A subtle Finder-style tag colour for distinguishing paired computers at a glance.
enum MacTagColor: String, CaseIterable, Identifiable, Sendable {
    case blue, indigo, purple, pink, orange, green, teal

    var id: String { rawValue }
    var name: String { rawValue.capitalized }
    var color: Color { Color(uiColor) }

    var uiColor: UIColor {
        switch self {
        case .blue: .systemBlue
        case .indigo: .systemIndigo
        case .purple: .systemPurple
        case .pink: .systemPink
        case .orange: .systemOrange
        case .green: .systemGreen
        case .teal: .systemTeal
        }
    }
}

/// Optional per-computer colour and short label stored beside `MacNicknames` in the App Group defaults.
enum MacTags {
    static let colorKey = "mac.tagColors"
    static let labelKey = "mac.tagLabels"
    static let maxLabelLength = 24
    static let presets = ["Work", "Home", "Personal", "Server"]

    static func color(for macID: String, in defaults: UserDefaults = SharedStorage.defaults) -> MacTagColor? {
        guard let raw = (defaults.dictionary(forKey: colorKey) as? [String: String])?[macID] else { return nil }
        return MacTagColor(rawValue: raw)
    }

    static func setColor(_ color: MacTagColor?, for macID: String, in defaults: UserDefaults = SharedStorage.defaults) {
        var all = defaults.dictionary(forKey: colorKey) as? [String: String] ?? [:]
        all[macID] = color?.rawValue
        defaults.set(all, forKey: colorKey)
    }

    static func label(for macID: String, in defaults: UserDefaults = SharedStorage.defaults) -> String? {
        (defaults.dictionary(forKey: labelKey) as? [String: String])?[macID]
    }

    static func normalizedLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maxLabelLength))
    }

    static func setLabel(_ label: String?, for macID: String, in defaults: UserDefaults = SharedStorage.defaults) {
        var all = defaults.dictionary(forKey: labelKey) as? [String: String] ?? [:]
        all[macID] = normalizedLabel(label)
        defaults.set(all, forKey: labelKey)
    }

    /// A computer that was reset answers under a new id. Paired again, it keeps what its old record was called, unless the
    /// new one already has a name, label or colour.
    static func carry(from old: String, to new: String, in defaults: UserDefaults = SharedStorage.defaults) {
        if MacNicknames.nickname(for: new, in: defaults) == nil {
            MacNicknames.set(MacNicknames.nickname(for: old, in: defaults), for: new, in: defaults)
        }
        if color(for: new, in: defaults) == nil { setColor(color(for: old, in: defaults), for: new, in: defaults) }
        if label(for: new, in: defaults) == nil { setLabel(label(for: old, in: defaults), for: new, in: defaults) }
    }

    static func forget(mac macID: String, in defaults: UserDefaults = SharedStorage.defaults) {
        setColor(nil, for: macID, in: defaults)
        setLabel(nil, for: macID, in: defaults)
    }
}

/// Compact Finder-style capsule showing a computer's custom label ("Work", "Server", etc.).
/// Uses primary text paired with a colour dot so contrast passes WCAG AA across every tag colour in light and dark mode.
struct MacTagBadge: View {
    let label: String
    var color: MacTagColor?

    var body: some View {
        let tint = color?.color ?? Color(.secondaryLabel)
        HStack(spacing: 4) {
            if let color {
                MacColorDot(color: color, size: 7)
            }
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(color == nil ? 0.12 : 0.14), in: .capsule)
        .overlay {
            if let color {
                Capsule().strokeBorder(color.color.opacity(0.28), lineWidth: 0.5)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Small solid dot showing a computer's tag colour when no text label is set.
struct MacColorDot: View {
    let color: MacTagColor
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(color.color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
