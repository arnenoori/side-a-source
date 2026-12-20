import AppKit
import SideACore
import SwiftUI

private final class UpdateHUDWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Non-blocking, Apple-native floating HUD for "Quit & Refresh", relocation, and up-to-date feedback.
/// Honors Reduce Motion, keyboard navigation, High Contrast, and VoiceOver.
@MainActor
final class UpdatePromptPanel {
    enum Mode: Equatable {
        case quitAndRefresh(version: String, isCritical: Bool, refreshing: Bool)
        case relocate(reason: AppCopies.BundleLocationStatus.RelocationReason, moving: Bool)
        case upToDate(version: String)
    }

    struct Callbacks {
        var onPrimary: @MainActor () -> Void
        var onSecondary: @MainActor () -> Void
        var onReleaseNotes: @MainActor () -> Void
    }

    private var window: NSPanel?
    private var currentMode: Mode?
    private var panelGeneration: UInt64 = 0
    private var autoDismissTask: Task<Void, Never>?
    private let observers = NotificationBag()

    var isVisible: Bool { window?.isVisible == true }

    func show(mode: Mode, callbacks: Callbacks) {
        panelGeneration &+= 1
        autoDismissTask?.cancel()
        autoDismissTask = nil
        let isNewAppearance = currentMode == nil || window?.isVisible != true
        currentMode = mode
        let content = UpdatePromptCard(mode: mode, callbacks: callbacks)
        let hosting = NSHostingView(rootView: content)
        let panel = window ?? makePanel()
        panel.contentView = hosting
        let fitting = hosting.fittingSize
        let size = NSSize(width: max(fitting.width, 300), height: max(fitting.height, 76))
        place(panel, size: size)

        if isNewAppearance {
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            panel.alphaValue = 0
            if NSApp.isActive {
                panel.makeKeyAndOrderFront(nil)
            } else {
                panel.orderFrontRegardless()
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = reduceMotion ? 0.12 : 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
            announce(mode: mode)
        } else {
            panel.alphaValue = 1
            if NSApp.isActive {
                panel.makeKeyAndOrderFront(nil)
            } else {
                panel.orderFrontRegardless()
            }
        }

        if case .upToDate = mode {
            let gen = panelGeneration
            autoDismissTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let self, self.panelGeneration == gen else { return }
                self.dismiss()
            }
        }
    }

    func dismiss() {
        panelGeneration &+= 1
        let expectedGen = panelGeneration
        autoDismissTask?.cancel()
        autoDismissTask = nil
        currentMode = nil
        guard let panel = window, panel.isVisible else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduceMotion ? 0.1 : 0.16
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                guard self?.panelGeneration == expectedGen else { return }
                panel?.orderOut(nil)
            }
        })
    }

    private func makePanel() -> NSPanel {
        let panel = UpdateHUDWindow(
            contentRect: NSRect(x: 0, y: 0, width: 312, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.setAccessibilityTitle("Side A Update")
        self.window = panel
        observers.observe(NSApplication.didChangeScreenParametersNotification, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.window, panel.isVisible else { return }
                self.place(panel, size: panel.frame.size)
            }
        }
        return panel
    }

    private func place(_ panel: NSPanel, size: NSSize) {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let margin: CGFloat = 14
        let origin = NSPoint(
            x: (visible.maxX - size.width - margin).rounded(),
            y: (visible.maxY - size.height - margin).rounded()
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func announce(mode: Mode) {
        let message: String
        switch mode {
        case .quitAndRefresh(let version, let critical, _):
            message = critical
                ? "Side A security update \(version) is ready. Quit and Refresh."
                : "Side A \(version) is ready. Quit and Refresh."
        case .relocate:
            message = "Move Side A to Applications to install updates."
        case .upToDate(let version):
            message = "Side A \(version) is up to date."
        }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }
}

private struct UpdatePromptCard: View {
    let mode: UpdatePromptPanel.Mode
    let callbacks: UpdatePromptPanel.Callbacks
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if let badge {
                        Text(badge)
                            .font(.system(size: 11))
                            .foregroundStyle(isCritical ? Color.orange : Color.secondary)
                    }
                }
                Spacer(minLength: 4)
                if case .quitAndRefresh = mode {
                    Button("Notes") { callbacks.onReleaseNotes() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                        .accessibilityLabel("Release notes")
                }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if let secondaryTitle {
                    Button(secondaryTitle) { callbacks.onSecondary() }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                        .disabled(isBusy)
                }
                Button {
                    callbacks.onPrimary()
                } label: {
                    HStack(spacing: 5) {
                        if isBusy {
                            ProgressView().controlSize(.mini)
                        }
                        Text(primaryTitle)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 312)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.35 : 0.14), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        switch mode {
        case .quitAndRefresh(let version, _, _): return "Side A \(version) is ready"
        case .relocate: return "Move Side A to Applications"
        case .upToDate(let version): return "Side A \(version) is up to date"
        }
    }

    private var badge: String? {
        switch mode {
        case .quitAndRefresh(_, let critical, let refreshing):
            if refreshing { return "Refreshing…" }
            return critical ? "Security update" : nil
        case .relocate(_, let moving):
            return moving ? "Moving…" : nil
        case .upToDate:
            return nil
        }
    }

    private var isCritical: Bool {
        if case .quitAndRefresh(_, let critical, _) = mode { return critical }
        return false
    }

    private var isBusy: Bool {
        switch mode {
        case .quitAndRefresh(_, _, let refreshing): return refreshing
        case .relocate(_, let moving): return moving
        case .upToDate: return false
        }
    }

    private var primaryTitle: String {
        switch mode {
        case .quitAndRefresh(_, _, let refreshing): return refreshing ? "Refreshing…" : "Quit & Refresh"
        case .relocate(_, let moving): return moving ? "Moving…" : "Move & Reopen"
        case .upToDate: return "OK"
        }
    }

    private var secondaryTitle: String? {
        switch mode {
        case .quitAndRefresh: return "Later"
        case .relocate: return "Not Now"
        case .upToDate: return nil
        }
    }
}
