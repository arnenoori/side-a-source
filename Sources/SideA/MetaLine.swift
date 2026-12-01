import SwiftUI

/// "app  ·  main  ·  5 minutes ago" in one line. What doesn't fit goes from the end a whole part at a time, so the line
/// never stops on a separator; only a first part too long by itself is cut short. VoiceOver reads every part.
struct MetaLine: View {
    let parts: [String]
    static let separator = "  ·  "

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Array(stride(from: parts.count, through: 1, by: -1)), id: \.self) { count in
                Text(parts.prefix(count).joined(separator: Self.separator)).lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(parts.joined(separator: ", "))
    }
}
