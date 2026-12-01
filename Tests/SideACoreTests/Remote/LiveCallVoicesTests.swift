import Foundation
@testable import SideACore
import SideAProtocol
import Testing

@Test func thePickerOffersEveryVoiceACallTakesOnce() {
    let names = LiveCall.catalogue.map(\.name)
    #expect(Set(names) == LiveCall.voices && names.count == LiveCall.voices.count)
    // The API's default first, then OpenAI's other recommendation.
    #expect(Array(names.prefix(2)) == ["marin", "cedar"])
}

/// The names OpenAI's speech endpoint takes (docs, read 2026-11-30); every other one exists only in a live call, has the
/// language its Live guide gives it, and is sampled by a live session instead.
@Test func everyVoiceHasASampleFromTheSpeechEndpointOrALiveSession() {
    let speaking = Set(LiveCall.catalogue.filter(\.speaks).map(\.name))
    #expect(speaking == ["alloy", "ash", "ballad", "cedar", "coral", "echo", "marin", "sage", "shimmer", "verse"])
    let first = LiveCall.catalogue.prefix(speaking.count).filter(\.speaks).count
    let unnamed = LiveCall.catalogue.filter { !$0.speaks && $0.accent == nil }
    #expect(first == speaking.count && unnamed.isEmpty)
    #expect(LiveCall.callVoices.first { $0.name == "marin" } == CallVoice(name: "marin", sample: true))
    #expect(LiveCall.callVoices.first { $0.name == "noeul" } == CallVoice(name: "noeul", accent: "Korean", sample: true))
    #expect(LiveCall.callVoices.allSatisfy { $0.sample == true })
}

@Test func eachSampleIsKeptUnderItsVoiceModelAndSentence() throws {
    let marin = LiveCall.sampleName("marin")
    #expect(marin == LiveCall.sampleName("marin"))
    #expect(LiveCall.sampleName("marin") != LiveCall.sampleName("cedar"))
    #expect(LiveCall.sampleName("marin").hasPrefix("marin-") && LiveCall.sampleName("marin").hasSuffix(".mp3"))
    #expect(LiveCall.sampleName("noeul").hasPrefix("noeul-") && LiveCall.sampleName("noeul").hasSuffix(".m4a"), "a live voice's is AAC")
    let body = try JSONDecoder().decode([String: String].self, from: LiveCall.speechBody("ash"))
    #expect(body == ["model": LiveCall.speechModel, "voice": "ash", "input": "Hi, I'm Ash, an AI voice. I'll keep an eye on your session for you.",
                     "response_format": "mp3"])
}

/// The primary WebSocket's frames, as OpenAI's Live reference gives them (2026-11-30).
@Test func aLiveSessionsFramesAreReadForItsAudioStartCloseAndRefusal() throws {
    let pcm = Data([1, 0, 2, 0])
    let delta = Data(#"{"type":"session.output_audio.delta","delta":"\#(pcm.base64EncodedString())"}"#.utf8)
    #expect(LiveCall.liveSampleEvent(delta) == .audio(pcm))
    #expect(LiveCall.liveSampleEvent(Data(#"{"type":"session.started","session":{"id":"live_1"}}"#.utf8)) == .started("live_1"))
    #expect(LiveCall.liveSampleEvent(Data(#"{"type":"session.started","session":{"id":"../../x"}}"#.utf8)) == .started(nil),
            "an id that isn't one never reaches the hang-up's path")
    #expect(LiveCall.liveSampleEvent(Data(#"{"type":"session.closed","reason":"close_requested"}"#.utf8)) == .closed)
    #expect(LiveCall.liveSampleEvent(Data(#"{"type":"session.output_transcript.delta","delta":"Hi"}"#.utf8)) == .other)
    #expect(LiveCall.liveSampleEvent(Data("not json".utf8)) == .other)
    let error = Data(#"{"type":"error","error":{"type":"invalid_request_error","code":"invalid_value","message":"Bad voice","param":"session.audio.output.voice"}}"#.utf8)
    #expect(LiveCall.liveSampleEvent(error) == .failed(code: "invalid_value", param: "session.audio.output.voice", message: "Bad voice"))
    #expect(LiveCall.refusesVoice(code: "invalid_value", param: "session.audio.output.voice", message: nil))
    #expect(!LiveCall.refusesVoice(code: "unknown_parameter", param: "session.store", message: "voice"), "a param that isn't the voice")
    let silence = try #require(try JSONSerialization.jsonObject(with: LiveCall.liveSampleSilence(100)) as? [String: String])
    #expect(silence["type"] == "session.input_audio.append" && Data(base64Encoded: silence["audio"] ?? "")?.count == 4800)
    let close = try #require(try JSONSerialization.jsonObject(with: LiveCall.liveSampleClose) as? [String: String])
    #expect(close == ["type": "session.close"])
}
