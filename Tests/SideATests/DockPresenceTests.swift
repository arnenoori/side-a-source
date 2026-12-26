import AppKit
@testable import SideA
import SwiftUI
import Testing

@MainActor
struct DockPresenceTests {
    /// What the Mac would have been told, in order.
    private final class Told {
        var steps: [String] = []
        var active = false
    }

    private func presence(_ told: Told, patience: Duration = .seconds(600)) -> DockPresence {
        DockPresence(system: .init(
            setPolicy: { told.steps.append($0 == .regular ? "dock" : "menu bar") },
            isActive: { told.active },
            comeForward: { _ in told.steps.append("forward") }
        ), patience: patience)
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func inTheDockUntilTheLastWindowCloses() async {
        let told = Told(), dock = presence(told), sessions = window(), settings = window()
        dock.set(menuBarOnly: true)
        #expect(told.steps == ["menu bar"])
        dock.opened(sessions)
        dock.opened(sessions)
        dock.opened(settings)
        #expect(told.steps == ["menu bar", "dock"])
        dock.closed(sessions)
        await settle()
        #expect(told.steps == ["menu bar", "dock"])
        dock.closed(settings)
        #expect(await eventually { told.steps == ["menu bar", "dock", "menu bar"] })
    }

    @Test func theSettingDecidesOnlyWithNoWindowOpen() async {
        let told = Told(), dock = presence(told), settings = window()
        dock.set(menuBarOnly: false)
        dock.opened(settings)
        dock.set(menuBarOnly: true)
        #expect(told.steps == ["dock"])
        dock.closed(settings)
        #expect(await eventually { told.steps == ["dock", "menu bar"] })
        dock.set(menuBarOnly: false)
        #expect(told.steps == ["dock", "menu bar", "dock"])
    }

    @Test func joinsTheDockBeforeItComesToTheFront() {
        let told = Told(), dock = presence(told), sessions = window()
        dock.set(menuBarOnly: true)
        dock.expectWindow()
        #expect(told.steps == ["menu bar", "dock"])
        told.active = true
        dock.opened(sessions)
        #expect(told.steps == ["menu bar", "dock"])
    }

    /// The menu bar stays empty when an app already in front joins the Dock.
    @Test func comesToTheFrontAgainWhenItAlreadyWas() {
        let told = Told(), dock = presence(told)
        dock.set(menuBarOnly: true)
        told.active = true
        dock.opened(window())
        #expect(told.steps == ["menu bar", "dock", "forward"])
    }

    @Test func leavesTheDockWhenNoWindowFollows() async {
        let told = Told(), dock = presence(told, patience: .milliseconds(1))
        dock.set(menuBarOnly: true)
        dock.expectWindow()
        #expect(await eventually { told.steps == ["menu bar", "dock", "menu bar"] })
    }

    @Test func nothingChangesBeforeTheAppHasLaunched() {
        let told = Told(), dock = presence(told)
        dock.expectWindow()
        dock.opened(window())
        #expect(told.steps.isEmpty)
    }

    @Test func aWindowsOwnNotificationsSayWhenItOpensAndCloses() async {
        let told = Told(), dock = presence(told), window = window()
        var asked = false
        dock.set(menuBarOnly: true)
        window.contentView = DockWindow.Watcher(dock: dock) { asked }
        let center = NotificationCenter.default
        center.post(name: NSWindow.didBecomeKeyNotification, object: window)
        #expect(told.steps == ["menu bar"], "macOS brought it back at launch and nobody asked for it")
        asked = true
        // SwiftUI keeps the window, so the same one opens again.
        for _ in 0..<2 {
            told.steps = []
            center.post(name: NSWindow.didBecomeKeyNotification, object: window)
            #expect(told.steps == ["dock"])
            center.post(name: NSWindow.willCloseNotification, object: window)
            #expect(await eventually { told.steps == ["dock", "menu bar"] })
        }
        told.steps = []
        center.post(name: NSWindow.didBecomeKeyNotification, object: window)
        window.contentView = nil
        #expect(await eventually { told.steps == ["dock", "menu bar"] })
    }
}
