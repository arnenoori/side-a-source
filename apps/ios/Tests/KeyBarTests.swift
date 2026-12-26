import XCTest
@testable import SideARemote

@MainActor
final class KeyBarTests: XCTestCase {
    func testEveryKeySendsWhatItSays() {
        let plain: [BarKey: String] = [
            .escape: "\u{1B}", .shiftTab: "\u{1B}[Z", .controlC: "\u{03}", .up: "\u{1B}[A", .down: "\u{1B}[B", .newline: "\n",
            .tab: "\t", .controlO: "\u{0F}", .controlR: "\u{12}", .left: "\u{1B}[D", .right: "\u{1B}[C"
        ]
        let control = plain.merging([.up: "\u{1B}[1;5A", .down: "\u{1B}[1;5B", .left: "\u{1B}[1;5D", .right: "\u{1B}[1;5C"]) { $1 }
        for key in BarKey.allCases {
            XCTAssertEqual(key.bytes(control: false), plain[key].map { Array($0.utf8) }, key.label)
            XCTAssertEqual(key.bytes(control: true), control[key].map { Array($0.utf8) }, "ctrl \(key.label)")
            XCTAssertNotEqual(key.text == nil, key.symbol == nil, "\(key.label) draws one thing")
        }
        XCTAssertEqual(Set(BarKey.main + BarKey.more), Set(BarKey.allCases))
    }

    func testControlHoldsForOneKeyAndLocksOnADoubleTap() {
        let start = Date(timeIntervalSince1970: 0)
        var control = ControlLatch()
        control.tap(now: start)
        XCTAssertTrue(control.on)
        control.used()
        XCTAssertFalse(control.on)

        control.tap(now: start + 10)
        control.tap(now: start + 10.2)
        XCTAssertEqual(control.state, .locked)
        control.used()
        XCTAssertEqual(control.state, .locked)
        control.tap(now: start + 20)
        XCTAssertFalse(control.on)

        control.tap(now: start + 30)
        control.tap(now: start + 32)
        XCTAssertFalse(control.on, "a slow second tap takes it back")
    }

    /// The seven and Hide Keyboard on the narrowest phone, at 40 points a cap.
    func testTheMainKeysFitTheNarrowestPhone() {
        let caps = CGFloat(BarKey.main.count + 2)
        XCTAssertLessThanOrEqual(caps * 40 + (caps - 1) * KeyBar.gap + 2 * 8, 375)
    }
}
