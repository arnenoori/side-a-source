import CoreGraphics
import Foundation
@testable import SideA
import SideAProtocol
import Testing

@Suite("Screen", .serialized)
@MainActor
struct ScreenTests {
    @Test func aPictureIsFittedWithinTheLongEdgeAndEvenOnBothSides() {
        #expect(ScreenCapture.fit(width: 3024, height: 1964, longEdge: 1600) == ScreenCapture.Size(width: 1600, height: 1038))
        #expect(ScreenCapture.fit(width: 1000, height: 501, longEdge: 1600) == ScreenCapture.Size(width: 1000, height: 500))
        #expect(ScreenCapture.fit(width: 0, height: 0, longEdge: 1600) == ScreenCapture.Size(width: 2, height: 2))
        let tall = ScreenCapture.fit(width: 900, height: 3001, longEdge: 1280)
        #expect(tall.height <= 1280 && tall.width.isMultiple(of: 2) && tall.height.isMultiple(of: 2))
    }

    @Test func aScrollAmountFromThePhoneIsClampedAndNeverNotANumber() {
        #expect(ScreenInput.wheel(.nan) == 0)
        #expect(ScreenInput.wheel(.infinity) == 0)
        #expect(ScreenInput.wheel(1e12) == 10_000)
        #expect(ScreenInput.wheel(-1e12) == -10_000)
        #expect(ScreenInput.wheel(12.6) == 13)
    }

    @Test func everyNamedKeyAndEveryLowercaseLetterHasACode() {
        let named: [ScreenKey] = [.return, .escape, .tab, .space, .delete, .forwardDelete, .left, .right, .up, .down, .home, .end, .pageUp, .pageDown]
        for key in named { #expect(ScreenInput.keyCode(key) != nil, "\(key.rawValue)") }
        for letter in "abcdefghijklmnopqrstuvwxyz0123456789" { #expect(ScreenInput.keyCode(ScreenKey(rawValue: String(letter))) != nil, "\(letter)") }
        #expect(ScreenInput.keyCode(ScreenKey(rawValue: "unknown")) == nil)
        #expect(ScreenInput.keyCode(.escape) == 53 && ScreenInput.keyCode(.tab) == 48 && ScreenInput.keyCode(ScreenKey(rawValue: "c")) == 8)
    }

    @Test func aReportThatCameLateIsDroppedSoTheWatcherNeverOutlivesTheSocket() {
        let share = ScreenShare()
        let hub = ScreenHub(queue: DispatchQueue(label: "screen-test"), share: share) { _ in nil }
        share.hub = hub
        share.began(device: "a", mode: .view, route: .direct, order: 1, from: hub)
        #expect(share.watcher?.device == "a")
        share.ended(device: "a", order: 2, from: hub)
        #expect(share.watcher == nil)
        share.began(device: "a", mode: .view, route: .direct, order: 1, from: hub)
        #expect(share.watcher == nil)
        share.began(device: "b", mode: .control, route: .relay, order: 4, from: hub)
        share.ended(device: "a", order: 3, from: hub)
        #expect(share.watcher?.device == "b" && share.watcher?.route == .relay)
    }

    /// Remote off and on again: the new hub counts from 1, and what the old one still had on its way changes nothing.
    @Test func aNewHubsFirstReportsAreHeardAndTheOldOnesLateOnesAreNot() {
        let share = ScreenShare()
        let old = ScreenHub(queue: DispatchQueue(label: "screen-test-old"), share: share) { _ in nil }
        share.hub = old
        for order in 1...6 { share.began(device: "a", mode: .view, route: .direct, order: order, from: old) }
        share.hub = nil
        #expect(share.watcher == nil)
        let new = ScreenHub(queue: DispatchQueue(label: "screen-test-new"), share: share) { _ in nil }
        share.hub = new
        share.began(device: "a", mode: .control, route: .relay, order: 1, from: new)
        #expect(share.watcher?.device == "a" && share.watcher?.mode == .control)
        share.ended(device: "a", order: 7, from: old)
        #expect(share.watcher?.device == "a")
        share.ended(device: "a", order: 2, from: new)
        #expect(share.watcher == nil)
    }

    @Test func aStillLanScreenAtItsStartingRateIsNotCalledReduced() {
        let start = ScreenLimits.direct.bitrate * 2 / 5
        #expect(!ScreenViewer.reduced(bitrate: start, on: .direct))
        #expect(!ScreenViewer.reduced(bitrate: ScreenLimits.direct.bitrate, on: .direct))
        #expect(ScreenViewer.reduced(bitrate: start - 1, on: .direct))
        #expect(ScreenViewer.reduced(bitrate: ScreenLimits.relay.bitrate, on: .relay))
    }
}

@MainActor
extension ScreenTests {
    @Test func everyRefusalHasItsOwnCloseCode() {
        let codes = ScreenClose.refusals.map(\.closeCode)
        #expect(Set(codes).count == codes.count)
    }
}
