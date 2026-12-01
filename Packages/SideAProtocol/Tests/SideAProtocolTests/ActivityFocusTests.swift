#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import SideAProtocol
import SideAProtocolFixtures
import Testing

private let key = PushKey(key: SymmetricKey(data: Data(repeating: 7, count: 32)), keyID: Data([1, 2, 3, 4]))
private let session = "8c1d2f3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f"

@Test func aFocusTagIsKeyedPerPhoneAndMatchesTheFixture() throws {
    let tag = ActivityFocusTag.make(session: session, key: key)
    #expect(tag == "xx5UIAHvYXlbvDTf" && tag.count == 16)
    // Its own key, derived from the push key: an HMAC under the push key itself is not the tag.
    let direct = Data(Data(HMAC<SHA256>.authenticationCode(for: Data(session.utf8), using: key.key)).prefix(12)).base64URL
    #expect(direct != tag && ActivityFocusTag.maker(key)(session) == tag)
    let other = PushKey(key: SymmetricKey(data: Data(repeating: 8, count: 32)), keyID: Data([1, 2, 3, 4]))
    #expect(ActivityFocusTag.make(session: session, key: other) != tag)
    #expect(ActivityFocusTag.make(session: "tmux-side-a", key: key) != ActivityFocusTag.make(session: "tmux-side-b", key: key))
    let fixture = try JSONDecoder().decode(ActivityContentState.self, from: Fixtures.data("ActivityContentState.working-focus"))
    #expect(fixture.focus == tag && fixture.focusPhase == .working)
}

@Test func theStateCarriesWholeSecondsAndDropsTheFocusWhole() throws {
    let tag = ActivityFocusTag.make(session: "tmux-fix-the-login-bug", key: key)
    let state = ActivityContentState(working: 2, waiting: 0, focus: tag, focusPhase: .done, focusSinceAt: 978_307_200 + 30.75)
    #expect(state.focusSince == 30)
    let plain = String(decoding: try JSONEncoder().encode(state.withoutFocus), as: UTF8.self)
    #expect(!plain.contains("focus"))
    #expect(state.withoutFocus == ActivityContentState(working: 2, waiting: 0))
}

@Test func anOlderPhoneReadsTheNewStateAndANewPhoneReadsTheOld() throws {
    /// `MacActivityAttributes.ContentState` as Build 40 and earlier have it.
    struct Before: Decodable { let working: Int; let waiting: Int; let topRequest: String?; let soonestReset: Double?; let tightestPercent: Int? }
    let done = try Fixtures.data("ActivityContentState.done-focus")
    let before = try JSONDecoder().decode(Before.self, from: done)
    #expect(before.working == 1 && before.waiting == 0)
    let quiet = try JSONDecoder().decode(ActivityContentState.self, from: Fixtures.data("ActivityContentState.quiet"))
    #expect(quiet.focus == nil && quiet.focusPhase == nil && quiet.focusSince == nil)
    #expect(!String(decoding: try JSONEncoder().encode(quiet), as: UTF8.self).contains("focus"))
    let unknown = try JSONDecoder().decode(ActivityContentState.self, from: Fixtures.data("future/ActivityContentState.unknown-phase"))
    #expect(unknown.focusPhase == ActivityPhase(rawValue: "paused") && unknown.focusPhase != .working && unknown.focusPhase != .done)
}
