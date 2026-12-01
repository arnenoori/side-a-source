import AppKit
import Foundation
@testable import SideA
import SwiftUI
import Testing

/// Pictures of Settings > iPhone > Dictation and Calls in each state, light and dark, for a design review:
/// `SIDEA_MACKEY_SHOTS=~/scratch/shots swift test --filter macKeyShots`. Skipped otherwise. Drawn in a window far off
/// screen, so nothing on the desktop is touched; the window is never key, so switches draw as in an inactive window.
private let shots = ProcessInfo.processInfo.environment["SIDEA_MACKEY_SHOTS"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
/// `SIDEA_MACKEY_PREFIX` names a round of pictures, so a later round sits beside an earlier one.
private let prefix = ProcessInfo.processInfo.environment["SIDEA_MACKEY_PREFIX"] ?? "mackey"

@MainActor private func shoot(_ scene: KeyScene, _ name: String) async throws {
    guard let shots else { return }
    _ = NSApplication.shared
    try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
    let size = CGSize(width: 520, height: 470)
    for dark in [false, true] {
        let view = Form { DictationCallsSection(transcription: scene.transcription, calls: scene.calls) }
            .formStyle(.grouped)
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- a screenshot, not an assertion: AppKit gives no signal that the window has drawn
        try await Task.sleep(for: .milliseconds(900))
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: shots.appendingPathComponent("\(prefix)-\(name)-\(dark ? "dark" : "light").png"))
        window.orderOut(nil)
    }
}

/// A saved key whose Test answered `answer`.
@MainActor private func tested(_ answer: Result<OpenAITranscription.Answer, OpenAITranscription.Failure>) async -> KeyScene {
    let scene = KeyScene()
    scene.transcription.save(KeyScene.key)
    scene.answer = answer
    await scene.transcription.runTest()
    return scene
}

@MainActor @Test(.enabled(if: shots != nil), .timeLimit(.minutes(10))) func macKeyShots() async throws {
    try await shoot(KeyScene(), "1-no-key")

    let checking = KeyScene()
    checking.transcription.save(KeyScene.key)
    checking.holds = true
    let running = Task { await checking.transcription.runTest() }
    try #require(await eventually { checking.waiting })
    try await shoot(checking, "2-checking")
    checking.release()
    await running.value

    let saved = KeyScene()
    saved.transcription.save(KeyScene.key)
    try await shoot(saved, "3-saved-calls-off")
    saved.calls.set(true)
    try await shoot(saved, "4-calls-on")

    try await shoot(await tested(.success(KeyScene.heard)), "5-works")
    try await shoot(await tested(KeyScene.refusal(401, code: "invalid_api_key", message: "Incorrect API key provided.")), "6-error-wrong-key")
    try await shoot(await tested(KeyScene.refusal(429, code: "insufficient_quota", message: "You exceeded your current quota.")), "7-error-no-credit")
    try await shoot(await tested(KeyScene.refusal(403, code: nil, message: "You have insufficient permissions for this operation.")), "8-error-no-audio-access")

    let custom = KeyScene()
    custom.transcription.save(KeyScene.key)
    custom.transcription.setModel("my-transcribe-model")
    try await shoot(custom, "9-custom-model")

    try await shoot(await tested(.failure(.unreachable)), "10-error-unreachable")
}
