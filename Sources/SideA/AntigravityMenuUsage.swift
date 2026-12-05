import SideAProtocol
import SwiftUI

struct AntigravityMenuUsage: View {
    let usage: AccountUsage

    var body: some View {
        let now = Date().timeIntervalSince1970
        let summary = breakdown(at: now)
        Group {
            MiniBar(label: "5h", window: usage.fiveHour)
                .help(summary)
                .accessibilityLabel("5-hour limit")
                .accessibilityValue(usage.fiveHour?.text(at: now) ?? "Unavailable")
            MiniBar(label: "wk", window: usage.weekly)
                .help(summary)
                .accessibilityLabel("Weekly limit")
                .accessibilityValue(usage.weekly?.text(at: now) ?? "Unavailable")
        }
    }

    private func breakdown(at now: Double) -> String {
        let groups = usage.displayWindows(for: .antigravity)
        guard !groups.isEmpty else { return "Antigravity usage" }
        return groups.map { "\($0.label): \($0.text(at: now))" }.joined(separator: "\n")
    }
}
