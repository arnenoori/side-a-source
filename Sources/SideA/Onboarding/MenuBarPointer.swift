import AppKit
import SwiftUI

/// The popover under the menu bar icon when the first run ends. Its window is gone by then, and a small gauge among
/// other icons is easy to miss.
@MainActor
final class MenuBarPointer: NSObject, NSPopoverDelegate {
    static let shared = MenuBarPointer()

    private var popover: NSPopover?

    /// Waits for the icon, which macOS can still be placing, and gives up when the menu bar has no room for it.
    func show() {
        Task {
            for _ in 0..<20 where popover == nil {
                try? await Task.sleep(for: .milliseconds(150))
                if let icon = Self.icon(among: NSApp.windows, screens: NSScreen.screens.map(\.frame)) { point(at: icon) }
            }
        }
    }

    private func point(at icon: NSView) {
        guard popover == nil else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = NSHostingController(rootView: MenuBarPointerText())
        popover.delegate = self
        self.popover = popover
        popover.show(relativeTo: icon.bounds, of: icon, preferredEdge: .minY)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "Side A lives in the menu bar.", .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func popoverDidClose(_ notification: Notification) { popover = nil }

    /// `MenuBarExtra` doesn't hand out its status item, so this looks for the window AppKit keeps it in. One pushed out of
    /// the menu bar, behind the notch say, is on no screen.
    static func icon(among windows: [NSWindow], screens: [CGRect]) -> NSView? {
        windows.first { window in
            String(describing: type(of: window)).contains("StatusBarWindow") && screens.contains { $0.intersects(window.frame) }
        }?.contentView
    }
}

struct MenuBarPointerText: View {
    var body: some View {
        Text("Side A lives here.")
            .font(.headline)
            .fixedSize()
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
    }
}
