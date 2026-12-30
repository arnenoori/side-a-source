import AppKit
import SwiftUI

/// Opens a permission's list in System Settings and keeps a bar over it with Side A's icon, to drag into the list.
@MainActor
final class PermissionGuide {
    static let shared = PermissionGuide()

    private static let settingsID = "com.apple.systempreferences"

    private(set) var asking: MacPermission?
    private var offered: Set<MacPermission> = []
    private var watching: Task<Void, Never>?
    private var panel: NSPanel?
    private let bar = PermissionBarModel()

    func ask(_ permission: MacPermission) {
        guard !permission.granted, let settings = permission.settings else { return }
        end()
        // A drag needs a mouse and eyes on both windows. macOS's own question adds a switch VoiceOver can reach.
        if NSWorkspace.shared.isVoiceOverEnabled { return permission.askTheMac() }
        asking = permission
        bar.allowed = false
        bar.dropped = { [weak self] in
            // Side A only learns of Screen Recording when it next opens, so the drop is all there is to wait for.
            if permission == .screenRecording { self?.end() }
        }
        NSWorkspace.shared.open(settings)
        watching = Task { [weak self] in
            var watch = PermissionWatch(now: Date())
            while !Task.isCancelled, let wait = self?.look(permission, &watch) { try? await Task.sleep(for: wait) }
        }
    }

    /// For something that works without the permission, only less well: System Settings opens for it once.
    func offer(_ permission: MacPermission) {
        guard offered.insert(permission).inserted else { return }
        ask(permission)
    }

    func end(_ permission: MacPermission? = nil) {
        guard permission == nil || permission == asking else { return }
        watching?.cancel()
        watching = nil
        asking = nil
        hide()
    }

    /// How long until the next look; nil once there is nothing left to wait for.
    private func look(_ permission: MacPermission, _ watch: inout PermissionWatch) -> Duration? {
        // The drag comes from the bar's window, which stays put until it ends.
        if bar.dragging { return .milliseconds(150) }
        let window = settingsWindow()
        let screen = window.flatMap { window in NSScreen.screens.first { $0.frame.intersects(window) } }
        let inFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.settingsID
        switch watch.next(granted: permission.granted, window: window, inFront: inFront, screen: screen?.visibleFrame, now: Date()) {
        case .show(let frame):
            show(frame)
            return .milliseconds(150)
        case .hide:
            hide()
            return .milliseconds(400)
        case .allowed:
            bar.allowed = true
            return .milliseconds(150)
        case .end:
            end()
            return nil
        }
    }

    /// Window bounds need no permission.
    private func settingsWindow() -> CGRect? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.settingsID).first,
              let top = NSScreen.screens.first?.frame.height else { return nil }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.compactMap { info -> CGRect? in
            guard info[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier, info[kCGWindowLayer as String] as? Int == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: bounds)
        }
        .max { $0.width * $0.height < $1.width * $1.height }
        .map { PermissionWatch.flipped($0, firstScreenHeight: top) }
    }

    private func show(_ frame: CGRect) {
        let panel = panel ?? makePanel()
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        guard !bar.shown else { return }
        bar.shown = true
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        fade(panel, to: 1)
    }

    private func hide() {
        guard bar.shown, let panel else { return }
        bar.shown = false
        fade(panel, to: 0) { [weak self] in
            if self?.bar.shown == false { self?.panel?.orderOut(nil) }
        }
    }

    private func fade(_ panel: NSPanel, to alpha: CGFloat, then done: (@MainActor @Sendable () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            panel.animator().alphaValue = alpha
        }, completionHandler: { Task { @MainActor in done?() } })
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: PermissionWatch.barSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Above System Settings, below macOS's password and Touch ID windows.
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: PermissionBar(model: bar) { [weak self] in self?.end() })
        self.panel = panel
        return panel
    }
}
