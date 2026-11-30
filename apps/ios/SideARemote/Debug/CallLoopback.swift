#if DEBUG
import SideARemoteShared
import SwiftUI

/// `--call-loopback`: the call's own WebKit transport with a second peer in its page in place of OpenAI and the Mac, to
/// show on a simulator or a device that the page gets the microphone, connects, plays the far side back and hears the
/// data channel. Nothing leaves the phone.
struct CallLoopback: View {
    @State private var run = Run()

    init?(arguments: [String]) {
        guard arguments.contains("--call-loopback") else { return nil }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Page") {
                    row("Secure context", run.probe["secure"])
                    row("Origin", run.probe["origin"])
                    row("getUserMedia", run.microphone)
                }
                Section("Line") {
                    row("Call", run.phase)
                    row("Loopback peer", run.loopback)
                    row("Data channel", run.stats["channel"])
                    row("Caption", run.caption)
                    row("Packets back", run.stats["packets"])
                    row("Level back", run.stats["audioLevel"])
                    row("Playing", run.stats["playing"])
                    row("Levels", String(format: "you %.2f · voice %.2f", run.levels.you, run.levels.voice))
                }
                Section("Audio session") {
                    row("Before", run.routeBefore)
                    row("During", run.routeDuring)
                    row("Speaker on", run.routeSpeaker)
                }
                if let failure = run.failure { Section("Failed") { Text(failure) } }
            }
            .font(.footnote.monospaced())
            .navigationTitle(run.passed ? "Loopback OK" : "Loopback")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task { await run.start() }
    }

    private func row(_ title: String, _ value: Any?) -> some View {
        LabeledContent(title) { Text(value.map { "\($0)" } ?? "–").multilineTextAlignment(.trailing) }
    }

    @Observable
    final class Run {
        nonisolated deinit {}

        var probe: [String: Any] = [:]
        var microphone: String?
        var phase = "idle"
        var loopback: String?
        var caption: String?
        var stats: [String: Any] = [:]
        var levels = CallLevels.silent
        var routeBefore = WebCallTransport.audioRoute
        var routeDuring: String?
        var routeSpeaker: String?
        var failure: String?
        @ObservationIgnored private var transport: WebCallTransport?

        var passed: Bool { probe["secure"] as? Bool == true && microphone != nil && phase == "connected" && caption != nil }

        func start() async {
            guard transport == nil else { return }
            guard await CallMicrophone.allowed() else { return failure = "The microphone is off for Side A Remote." }
            let transport = WebCallTransport()
            self.transport = transport
            transport.onPage = { [weak self] message in
                guard let self else { return }
                if message["kind"] as? String == "loopback", let state = message["state"] as? String { loopback = state }
                if message["kind"] as? String == "microphone" {
                    let label = message["label"] as? String ?? ""
                    let settings = message["settings"] as? [String: Any] ?? [:]
                    microphone = "\(label.isEmpty ? "track" : label) · echoCancellation \(settings["echoCancellation"].map { "\($0)" } ?? "?")"
                }
            }
            Task { [weak self] in
                for await event in transport.events {
                    guard let self else { return }
                    switch event {
                    case .connecting: phase = "connecting"
                    case .connected:
                        phase = "connected"
                        routeDuring = WebCallTransport.audioRoute
                    case .levels(let heard): levels = heard
                    case .caption(let line): caption = line.text
                    case .ended(let reason): phase = "ended: \(reason)"
                    }
                }
            }
            do {
                try await transport.start { [weak transport] offer in try await transport?.loopbackAnswer(offer) ?? "" }
                probe = transport.probe
            } catch {
                probe = transport.probe
                failure = "\(error)"
                return
            }
            transport.setSpeaker(true)
            routeSpeaker = WebCallTransport.audioRoute
            while !Task.isCancelled {
                stats = await transport.loopbackStats()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
#endif
