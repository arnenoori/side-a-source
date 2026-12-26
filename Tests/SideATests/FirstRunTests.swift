import AppKit
@testable import SideA
import Testing

/// The Mac as the first run sees it, without touching this one.
@MainActor private final class FakeMac {
    let defaults = temporaryDefaults()
    var menuBarOnly = true
    var login = OnboardingModel.LoginStatus.disabled
    var needsApproval = false

    func run(first: Bool = true) -> OnboardingModel {
        OnboardingModel(system: .init(isDemo: false, bundleURL: URL(fileURLWithPath: "/Applications/Side A.app"),
                                      readMenuBarOnly: { self.menuBarOnly }, applyMenuBarOnly: { self.menuBarOnly = $0 },
                                      readLoginStatus: { self.login }, applyLoginItem: { self.login = $0 ? self.needsApproval ? .requiresApproval : .enabled : .disabled },
                                      openLoginItems: {}, defaults: defaults), firstRun: first)
    }
    func opens(hasConfig: Bool) -> Bool {
        OnboardingModel.shouldPresentAtLaunch(hasConfig: hasConfig, isDemo: false, arguments: [], defaults: defaults)
    }
}

@MainActor @Test func aFirstRunCutShortComesBackWhereItStopped() {
    let mac = FakeMac()
    #expect(mac.opens(hasConfig: false))
    let first = mac.run()
    // Quit on the first page: by the next launch Side A has written its config file.
    #expect(mac.opens(hasConfig: true))
    first.advance()
    first.showInDock = false
    first.advance()
    #expect(first.step == .loginItem)
    // Quit, or the window closed, on the last page.
    #expect(mac.opens(hasConfig: true))
    let second = mac.run()
    #expect(second.step == .loginItem)
    #expect(!second.showInDock, "the answer given before it stopped is kept")
    #expect(second.finish())
    #expect(mac.menuBarOnly && mac.login == .enabled)
    #expect(!mac.opens(hasConfig: true))
    #expect(!mac.opens(hasConfig: false))
}

@MainActor @Test func aRunClosedWhileMacOSWaitsForApprovalIsNotOver() {
    let mac = FakeMac()
    mac.needsApproval = true
    let model = mac.run()
    #expect(!model.finish() && model.needsLoginApproval)
    #expect(mac.opens(hasConfig: true), "the window was closed there, not finished")
    #expect(model.finish(), "Done again ends it, approved or not")
    #expect(!mac.opens(hasConfig: true))
}

@MainActor @Test func skippingTheFirstRunEndsItAndChangesNothing() {
    let mac = FakeMac()
    mac.run().skip()
    #expect(!mac.opens(hasConfig: false))
    #expect(mac.menuBarOnly && mac.login == .disabled)
}

@MainActor @Test func peopleWhoAlreadyUseSideANeverGetTheFirstRun() {
    let mac = FakeMac()
    #expect(!mac.opens(hasConfig: true))
    // Opened from the Help menu and left halfway: that one doesn't come back.
    mac.run(first: false).advance()
    #expect(!mac.opens(hasConfig: true))
}

@Test func removingSideATakesOnlyItsOwnTileOutOfTheDock() {
    func tile(_ id: String, _ url: String) -> [String: Any] {
        ["tile-type": "file-tile", "tile-data": ["bundle-identifier": id, "file-data": ["_CFURLString": url, "_CFURLStringType": 15]]]
    }
    let app = URL(fileURLWithPath: "/Applications/Side A.app")
    nonisolated(unsafe) var dock = [tile("com.apple.Safari", "file:///Applications/Safari.app/"), tile("", "file:///Applications/Side%20A.app/"),
                                    tile("com.example.sidea", "file:///Users/you/Applications/Side%20A.app/")]
    nonisolated(unsafe) var writes = 0, restarts = 0
    let pin = DockPin(store: .init(read: { dock }, write: { dock = $0; writes += 1; return true }, reload: { restarts += 1 }))
    #expect(pin.remove(bundleURL: app, bundleID: "com.example.sidea"))
    #expect(dock.compactMap { ($0["tile-data"] as? [String: Any])?["bundle-identifier"] as? String } == ["com.apple.Safari"])
    // Nothing of ours there: the Dock is left alone.
    #expect(!pin.remove(bundleURL: app, bundleID: "com.example.sidea"))
    #expect(writes == 1 && restarts == 1)
}

private final class FakeStatusBarWindow: NSWindow {}

@MainActor @Test func thePointerFindsTheMenuBarIconOnlyWhereItCanBeSeen() {
    _ = NSApplication.shared
    func window(statusBar: Bool, _ frame: CGRect) -> NSWindow {
        let window = statusBar ? FakeStatusBarWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
            : NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let other = window(statusBar: false, CGRect(x: 900, y: 876, width: 40, height: 24))
    let hidden = window(statusBar: true, CGRect(x: -4000, y: 876, width: 40, height: 24))
    let seen = window(statusBar: true, CGRect(x: 1200, y: 876, width: 40, height: 24))
    #expect(MenuBarPointer.icon(among: [other, hidden], screens: [screen]) == nil)
    #expect(MenuBarPointer.icon(among: [other, hidden, seen], screens: [screen]) === seen.contentView)
}
