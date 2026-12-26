import Foundation
import Testing
@testable import SideA

@Suite("RemotePrefs")
struct RemotePrefsTests {
    @Test func defaultsPersistAndResetWithoutTouchingStandardDefaults() {
        let defaults = temporaryDefaults()

        let prefs = RemotePrefs(defaults: defaults)
        #expect(!prefs.enabled)
        #expect(!prefs.lan)
        #expect(prefs.anywhere)
        #expect(prefs.savedPort == 0)

        prefs.enabled = true
        prefs.lan = true
        prefs.anywhere = false
        prefs.savedPort = 47803

        let reloaded = RemotePrefs(defaults: defaults)
        #expect(reloaded.enabled)
        #expect(reloaded.lan)
        #expect(!reloaded.anywhere)
        #expect(reloaded.savedPort == 47803)

        reloaded.resetEnabled()
        #expect(!reloaded.enabled)
    }

    @Test func thePairingCodeOpensByItselfOnlyTheFirstTimeRemoteIsSwitchedOnWithNothingPaired() {
        let prefs = RemotePrefs(defaults: temporaryDefaults())
        var code = FirstCode()
        func opens() -> Bool { code.opens(prefs: prefs) }
        #expect(!opens())
        code.switched(true, nothingPaired: false, prefs: prefs)
        #expect(!code.waits)
        // Off again before this Mac could be reached: it wasn't shown yet, so it still will be.
        code.switched(true, nothingPaired: true, prefs: prefs)
        code.switched(false, nothingPaired: true, prefs: prefs)
        #expect(!opens())
        code.switched(true, nothingPaired: true, prefs: prefs)
        #expect(opens() && !opens())
        code.switched(false, nothingPaired: true, prefs: prefs)
        code.switched(true, nothingPaired: true, prefs: prefs)
        #expect(!opens())
    }
}
