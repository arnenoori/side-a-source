import Foundation
import SideAProtocol
import SideAProtocolFixtures
import Testing

private func object(_ value: some Encodable) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(value)) as? [String: Any])
}

@Test func callSetupBodiesDecodeFromTheirFixtures() throws {
    let ready = try JSONDecoder().decode(CallSettings.self, from: Fixtures.data("CallSettings.ready"))
    #expect(ready.ready && ready.voice == "cedar" && ready.pricePerMinute == 0.05)
    #expect(ready.voices == [CallVoice(name: "marin", sample: true), CallVoice(name: "cedar", sample: true), CallVoice(name: "pearl", accent: "Australian English")])
    let fresh = try JSONDecoder().decode(CallSettings.self, from: Fixtures.data("CallSettings.no-key"))
    #expect(!fresh.ready && !fresh.hasKey && fresh.voices.last?.accent == "Korean")
    #expect(try JSONDecoder().decode(CallSettingsChange.self, from: Fixtures.data("CallSettingsChange.on")) == CallSettingsChange(on: true))
    #expect(try JSONDecoder().decode(CallSettingsChange.self, from: Fixtures.data("CallSettingsChange.voice")) == CallSettingsChange(voice: "cedar"))
    #expect(try JSONDecoder().decode(CallKey.self, from: Fixtures.data("CallKey")) == CallKey(key: "sk-test-key"))
    // A newer Mac's fields and voices still read.
    let newer = try JSONDecoder().decode(CallSettings.self, from: Fixtures.data("future/CallSettings.unknown-fields"))
    #expect(newer.voice == "willow" && newer.voices == [CallVoice(name: "willow")] && newer.pricePerMinute == nil)
}

@Test func emptyCallSetupFieldsAreLeftOutNotNull() throws {
    #expect(try object(CallVoice(name: "marin")).keys.sorted() == ["name"])
    #expect(try object(CallSettingsChange()).isEmpty)
    #expect(try object(CallSettingsChange(voice: "ash")).keys.sorted() == ["voice"])
    #expect(try object(CallSettings(on: false, hasKey: false, voice: "marin", voices: [])).keys.sorted() == ["hasKey", "on", "voice", "voices"])
}

/// Each signature sets one thing: a key's subject is that key's digest; a change's, the change's; and neither is the other.
@Test func callSetupSubjectsBindWhatWasSigned() throws {
    let key = ConfirmMessage.subject(callKey: CallKey(key: "sk-test-key"))
    #expect(key.hasPrefix("key:") && !key.contains("sk-test"))
    #expect(key == ConfirmMessage.subject(callKey: CallKey(key: "sk-test-key")))
    #expect(key != ConfirmMessage.subject(callKey: CallKey(key: "sk-test-key2")))
    let on = try ConfirmMessage.subject(callSettings: CallSettingsChange(on: true))
    let off = try ConfirmMessage.subject(callSettings: CallSettingsChange(on: false))
    let both = try ConfirmMessage.subject(callSettings: CallSettingsChange(on: true, voice: "ash"))
    #expect(on.hasPrefix("settings:") && on != off && on != both)
    #expect(CallSetupRoute.sample("marin") == "/v1/call/voices/marin/sample")
}

@Test func aPastedKeyIsTrimmedAndOneWithAnythingInsideIsRefused() {
    #expect(CallKey.cleaned("  sk-test-key\n") == "sk-test-key")
    #expect(CallKey.cleaned("sk-test key") == nil && CallKey.cleaned("sk-test-\u{200B}key") == nil && CallKey.cleaned("sk\u{7}key") == nil)
    #expect(CallKey.cleaned("   ") == nil && CallKey.cleaned(String(repeating: "k", count: CallSetupRoute.longestKey + 1)) == nil)
    #expect(CallKey.cleaned(String(repeating: "k", count: CallSetupRoute.longestKey)) != nil)
}

@Test func aKeyNeverPrints() {
    let key = CallKey(key: "sk-test-secret")
    var dumped = ""
    dump(key, to: &dumped)
    #expect(!"\(key)".contains("secret") && !String(reflecting: key).contains("secret") && !dumped.contains("secret"))
}
