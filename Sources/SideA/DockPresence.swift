import AppKit
import SwiftUI

/// Whether Side A is in the Dock and ⌘Tab, with its menus at the top of the screen. It always is while Sessions or
/// Settings is open. With neither open, the setting decides.
@MainActor
final class DockPresence {
    /// What reaches the Mac. A test passes its own, so a test run never joins the Dock.
    struct System {
        var setPolicy: @MainActor (NSApplication.ActivationPolicy) -> Void = { NSApp.setActivationPolicy($0) }
        var isActive: @MainActor () -> Bool = { NSApp.isActive }
        var comeForward: @MainActor (NSApplication.ActivationPolicy) -> Void = DockPresence.comeForward
    }

    private let system: System
    private let patience: Duration
    /// nil until the app has launched: before that, and in every test that doesn't ask, nothing changes.
    private var menuBarOnly: Bool?
    private var policy: NSApplication.ActivationPolicy?
    private var open: Set<ObjectIdentifier> = []
    private var expecting: Task<Void, Never>?

    init(system: System = System(), patience: Duration = .seconds(3)) {
        self.system = system
        self.patience = patience
    }

    func set(menuBarOnly: Bool) {
        self.menuBarOnly = menuBarOnly
        update()
    }

    /// Call before activating Side A to open a window. macOS draws an app's menus when it comes to the front, so Side A
    /// has to join the Dock first. If no window follows, it leaves again.
    func expectWindow() {
        guard open.isEmpty else { return }
        expecting?.cancel()
        expecting = Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            guard !Task.isCancelled, let self else { return }
            expecting = nil
            update()
        }
        update()
    }

    func opened(_ window: NSWindow) {
        guard open.insert(ObjectIdentifier(window)).inserted else { return }
        expecting?.cancel()
        expecting = nil
        update()
    }

    func closed(_ window: NSWindow) {
        guard open.remove(ObjectIdentifier(window)) != nil else { return }
        // The window is still on its way out here.
        Task { update() }
    }

    private func update() {
        guard let menuBarOnly else { return }
        let next: NSApplication.ActivationPolicy = menuBarOnly && open.isEmpty && expecting == nil ? .accessory : .regular
        guard next != policy else { return }
        let inFront = policy != nil && system.isActive()
        policy = next
        system.setPolicy(next)
        if inFront { system.comeForward(next) }
    }

    /// Side A was already in front when it changed. Joining the Dock then leaves the menu bar empty until Side A comes to
    /// the front again, so the Dock takes its place for a moment. Leaving it puts the windows still open, such as the 3D
    /// player, behind other apps.
    private static func comeForward(_ policy: NSApplication.ActivationPolicy) {
        guard policy == .regular else {
            if NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) { NSApp.activate(ignoringOtherApps: true) }
            return
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.activate()
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

/// Put behind a window's content: tells `DockPresence` when that window opens and closes. A SwiftUI scene keeps its window
/// and its views after a close, so the window's own notifications say it and not the views'.
struct DockWindow: NSViewRepresentable {
    let dock: DockPresence
    /// False for a window macOS brought back at launch and Side A closes again.
    var counts: @MainActor () -> Bool = { true }

    func makeNSView(context: Context) -> Watcher { Watcher(dock: dock, counts: counts) }
    func updateNSView(_ view: Watcher, context: Context) {}

    final class Watcher: NSView {
        private let dock: DockPresence
        private let counts: @MainActor () -> Bool
        private weak var watched: NSWindow?

        init(dock: DockPresence, counts: @escaping @MainActor () -> Bool) {
            self.dock = dock
            self.counts = counts
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== watched else { return }
            let center = NotificationCenter.default
            if let watched {
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
                    center.removeObserver(self, name: name, object: watched)
                }
                dock.closed(watched)
            }
            watched = window
            guard let window else { return }
            center.addObserver(self, selector: #selector(becameKey), name: NSWindow.didBecomeKeyNotification, object: window)
            // A window that opens behind another app never becomes key.
            center.addObserver(self, selector: #selector(becameVisible), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            center.addObserver(self, selector: #selector(willClose), name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func becameKey() { opened() }
        @objc private func becameVisible() { if window?.isVisible == true, window?.occlusionState.contains(.visible) == true { opened() } }
        @objc private func willClose() { if let window { dock.closed(window) } }
        private func opened() { if let window, counts() { dock.opened(window) } }
    }
}
