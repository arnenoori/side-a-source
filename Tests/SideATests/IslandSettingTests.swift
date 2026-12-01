import Carbon.HIToolbox
import Foundation
@testable import SideA
import Testing

/// Keys as the island would take them, without taking system-wide ones from whoever runs the tests.
@MainActor private final class TakenKeys: HotKeyRegistrar {
    var taken: [HotKeys.Key] = []
    func register(_ bindings: [(HotKeys.Key, () -> Void)]) { taken = bindings.map(\.0) }
    func unregister() { taken = [] }
}

/// The Dynamic Island switch, turned in Settings or arriving from another Mac, takes the panel and the ⌃⌥ keys with
/// it: off frees the keys a waiting request holds and hides the panel, on takes them back. Without `settingChanged`
/// the keys stayed taken and the panel stayed up, ignoring clicks.
@MainActor @Test func theIslandSwitchTakesThePanelAndItsKeysWithIt() {
    let store = AccountStore(demo: true, root: FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString.prefix(8))"))
    defer { try? FileManager.default.removeItem(at: store.root) }
    let island = store.island
    var on = true
    let keys = TakenKeys()
    island.isOn = { on }
    island.hotKeys = keys
    island.preview()
    let allow = HotKeys.Key.controlOption(kVK_ANSI_Y)
    #expect(island.visible && keys.taken.contains(allow))

    on = false
    island.settingChanged()
    #expect(!island.visible && keys.taken.isEmpty)

    on = true
    island.settingChanged()
    #expect(island.visible && keys.taken.contains(allow))
}
