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
}
