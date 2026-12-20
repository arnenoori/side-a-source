#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
@testable import SideACore
import SideAProtocol
import Testing

private let phones = ["you", "alex"].map { LiveActivities.Device(id: $0, wanted: true, canStart: true, focus: true) }
private let busy = ActivityContentState(working: 1, waiting: 0)
private let idle = ActivityContentState(working: 0, waiting: 0)

@Test func reportingAndSwipingCardsStayLocalToThePhone() {
    StateExplorer.fuzz(LiveActivities.init, seeds: [3, 67, 901], steps: 90, event: { $0.index(6) }) { state, draw, trace in
        let phone = phones[draw % 2]
        let card = "\(phone.id)-activity"
        switch draw / 2 {
        case 0:
            _ = state.changed(busy, devices: phones, now: 0)
            let extras = state.reported(phone.id, activities: [card, card, card + "-extra"], now: 0)
            #expect(extras.allSatisfy { $0 == .end(device: phone.id, activity: card + "-extra") }, trace)
        case 1:
            let other = phones[1 - draw % 2].id
            let before = state.cards[other]
            _ = state.reported(phone.id, activities: [], now: 0)
            #expect(state.cards[other] == before, trace)
            if state.cards[phone.id] == .dismissed {
                let actions = state.changed(busy, devices: phones, now: 0)
                #expect(!actions.contains(.start(device: phone.id)), trace)
            }
        default:
            let off = LiveActivities.Device(id: phone.id, wanted: false, canStart: false)
            let actions = state.changed(busy, devices: [off], now: 0)
            #expect(!actions.contains(.start(device: phone.id)), trace)
            if case .running = state.cards[phone.id] { Issue.record(Comment(rawValue: "Off phone still has a running card. \(trace)")) }
        }
    }
}

@Test func idleCleanupAndAlertDeliveryRespectTheirExactBoundaries() throws {
    let phone = phones[0]
    let session = "alex-private-session"
    let done = ActivityFocusPicker.Focus(session: session, phase: .done, since: 100)
    for age in [0.0, 29, 30, 31] {
        var state = LiveActivities()
        _ = state.changed(busy, devices: [phone], now: 0)
        _ = state.reported(phone.id, activities: ["card"], now: 0)
        _ = state.finished(session, alerting: [phone], now: 100)
        let shown = state.changed(idle, focus: done, devices: [phone], now: 100 + age)
        let alert = LiveActivities.Action.update(device: phone.id, activity: "card", priority: 10, alert: true)
        #expect(shown.contains(alert) == (age <= 30))
        #expect(state.changed(idle, focus: done, devices: [phone], now: 999 + age).isEmpty)
        #expect(state.changed(idle, focus: done, devices: [phone], now: 1000 + age) == [.end(device: phone.id, activity: "card")])
        #expect(!state.active)
        let wires = (1...2).map { seed in
            let key = PushKey(key: SymmetricKey(data: Data(repeating: UInt8(seed), count: 32)), keyID: Data([1, 2, 3, 4]))
            return state.view(for: phone).wire(tag: ActivityFocusTag.maker(key))
        }
        #expect(wires[0].focus != nil && wires[0].focus != wires[1].focus)
        for wire in wires { #expect(!String(decoding: try JSONEncoder().encode(wire), as: UTF8.self).contains(session)) }
        #expect(state.view(for: .init(id: "you", wanted: true, canStart: true)).focus == nil)
    }
}
