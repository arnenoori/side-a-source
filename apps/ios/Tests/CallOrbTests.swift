import Metal
import SideAProtocol
import XCTest
@testable import SideARemote

@MainActor
final class CallOrbTests: XCTestCase {
    func testEachMoodComesFromWhatTheCallIsDoing() {
        let live = CallPhase.live(since: .now)
        func mood(_ phase: CallPhase = live, speaker: CallSpeaker? = nil, last: CallSpeaker? = nil, working: Bool = false, waiting: Bool = false,
                  away: Bool = false) -> CallMood {
            CallMood(phase: phase, speaker: speaker, lastSpeaker: last, working: working, waiting: waiting, away: away)
        }
        XCTAssertEqual(mood(.idle), .connecting)
        XCTAssertEqual(mood(.connecting, speaker: .voice), .connecting)
        XCTAssertEqual(mood(), .listening)
        XCTAssertEqual(mood(last: .voice), .listening, "the voice has answered: back to listening")
        XCTAssertEqual(mood(speaker: .you, last: .you), .hearing)
        XCTAssertEqual(mood(last: .you), .thinking, "you've stopped and nothing has answered yet")
        XCTAssertEqual(mood(last: .voice, working: true), .thinking, "an instruction on its way to the agent")
        XCTAssertEqual(mood(speaker: .voice, last: .you), .speaking)
        XCTAssertEqual(mood(last: .you, waiting: true), .needsYou)
        XCTAssertEqual(mood(speaker: .voice, waiting: true), .speaking, "the voice still speaks over a waiting card")
        XCTAssertEqual(mood(speaker: .voice, away: true), .reconnecting)
        XCTAssertEqual(mood(.ending(.hungUp), speaker: .voice), .ended)
        XCTAssertEqual(mood(.ended(.dropped)), .ended)
    }

    func testTheShaderCompilesOnThisGPU() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no GPU here") }
        let library = try await device.makeLibrary(source: CallOrbShader.source, options: nil)
        XCTAssertNotNil(library.makeFunction(name: CallOrbShader.vertex))
        XCTAssertNotNil(library.makeFunction(name: CallOrbShader.fragment))
        CallOrbGPU.shared.prepare()
        try await until("compiled") { CallOrbGPU.shared.stage != .compiling }
        XCTAssertEqual(CallOrbGPU.shared.stage, .ready)
        XCTAssertNotNil(CallOrbGPU.shared.pipeline)
    }

    func testTheUniformsAreLaidOutAsTheShaderReadsThem() throws {
        // Four floats a field, none between and none after, in the shader's order.
        let fields = Mirror(reflecting: CallOrbUniforms()).children.compactMap { $0.label }
        XCTAssertEqual(MemoryLayout<CallOrbUniforms>.stride, fields.count * 16)
        XCTAssertEqual(MemoryLayout<CallOrbUniforms>.offset(of: \.turnB), (fields.count - 1) * 16)
        let source = CallOrbShader.source
        let start = try XCTUnwrap(source.range(of: "struct Orb {")), end = try XCTUnwrap(source.range(of: "};", range: start.upperBound..<source.endIndex))
        let declared = source[start.upperBound..<end.lowerBound].split(separator: "\n").compactMap { line -> String? in
            let words = line.split(whereSeparator: { $0 == " " || $0 == ";" })
            return words.first == "float4" && words.count > 1 ? String(words[1]) : nil
        }
        XCTAssertEqual(declared, fields)
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }
}
