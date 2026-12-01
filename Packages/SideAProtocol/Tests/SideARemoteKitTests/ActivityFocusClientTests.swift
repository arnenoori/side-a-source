import SideAProtocol
@testable import SideARemoteKit
import Testing

@Test func thePhoneSaysItDrawsTheActivityFocus() {
    #expect(ClientInfo.current.capabilities.contains(.activityFocus))
    #expect(Capability.activityFocus.rawValue == "activity.focus")
}
