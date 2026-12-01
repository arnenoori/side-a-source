import AVKit
import XCTest
@testable import SideARemote

/// The call's audio control: the system's route picker, claiming no route, since WebKit's sound plays through a session
/// the app can neither set nor read.
@MainActor
final class CallRouteTests: XCTestCase {
    func testTheAudioControlIsTheSystemPickerAndNamesNoRoute() {
        let picker = AVRoutePickerView()
        CallRouteButton.configure(picker)
        XCTAssertEqual(picker.accessibilityLabel, "Audio")
        XCTAssertNil(picker.accessibilityValue, "no Speaker, iPhone or headset it can't know is so")
        XCTAssertTrue(picker.accessibilityTraits.contains(.button))
        XCTAssertEqual(picker.tintColor, .clear, "its own glyph hidden: the call's face shows under it")
        XCTAssertEqual(picker.activeTintColor, .clear)
        XCTAssertFalse(picker.prioritizesVideoDevices)
    }
}
