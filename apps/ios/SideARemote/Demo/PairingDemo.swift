#if DEBUG
import CoreImage
import CoreImage.CIFilterBuiltins
import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// Pairing without a camera or a Mac, for the simulator and for screenshots. `--pairing-demo <scenario>` opens the
/// scanner at launch, or with `--pairing-link` the confirmation a pairing link opens; in the simulator any scanner uses
/// the stand-in camera and plays `pairs`. `--pairing-after <seconds>` waits before opening it, `--pairing-stop <stage>`
/// holds the flow at that stage, `--pairing-first` forgets the accent so the picker shows, and `--pairing-accent <name>`
/// picks one. A failing scenario fails once, then pairs on the next try. The failures are the real `PairingFailure`
/// for the real error.
enum PairingDemo {
    enum Scenario: String, CaseIterable {
        case pairs, closed, localnet, tls, ratelimit, mismatch, declined, timeout, notsidea
    }

    static let payload = "https://getsidea.com/pair#v=2&a=100.101.12.4:47800&l=192.168.1.24:47800&fp=\(String(repeating: "A", count: 43))"
        + "&n=MacBook%20Pro&m=\(macID)&c=ABCD2345"
    private static let macID = "demo-mac"

    static var launched: Scenario? { value(after: "--pairing-demo").flatMap(Scenario.init(rawValue:)) }
    static var stop: LensStage.Kind? { value(after: "--pairing-stop").flatMap(LensStage.Kind.init(rawValue:)) }
    static var linked: Bool { ProcessInfo.processInfo.arguments.contains("--pairing-link") }
    /// `--pairing-after <seconds>`: the flow opens that long after launch, so a screen recording starts on a settled app.
    static var delay: Duration? { value(after: "--pairing-after").flatMap(Double.init).map { .seconds($0) } }

    /// `--pairing-camera refused|failed|unavailable`: the scanner as it is without a camera.
    static var scanner: ScannerMode? {
        switch value(after: "--pairing-camera") {
        case "refused": .refused
        case "failed": .failed
        case "unavailable": .unavailable
        default: nil
        }
    }

    /// The simulator has no camera, so its scanner always uses the stand-in.
    static var camera: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        launched != nil
        #endif
    }

    /// The script for a run on the demo's own code; any other code (a real Mac's link in the simulator) really pairs.
    static func script(for invitation: PairingClient.Invitation) -> PairingRun.Script? {
        guard invitation.macID == macID else { return nil }
        let scenario = launched ?? .pairs
        return { attempt in
            let steps = steps(scenario, first: attempt == 1)
            guard let stop else { return steps.map(\.beat) }
            guard stop != .reaching else { return [] }
            var kept: [PairingRun.Beat] = []
            for step in steps {
                kept.append(step.beat)
                if step.kind == stop { break }
            }
            return kept
        }
    }

    static var invitation: PairingClient.Invitation? { URL(string: payload).flatMap(PairingLink.invitation) }

    /// What the launch arguments ask of the accent, before the flow starts.
    static func prepareAccent() {
        if ProcessInfo.processInfo.arguments.contains("--pairing-first") {
            SharedStorage.defaults.removeObject(forKey: Accent.key)
        } else if let accent = value(after: "--pairing-accent").flatMap(Accent.init(rawValue:)) {
            SharedStorage.defaults.set(accent.rawValue, forKey: Accent.key)
        }
    }

    static let qr: CGImage? = {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }()

    private static func value(after flag: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    private struct Step {
        let after: Duration
        let kind: LensStage.Kind
        let phase: () async -> PairingRun.Phase

        var beat: PairingRun.Beat { PairingRun.Beat(after: after, phase: phase) }
    }

    private static func steps(_ scenario: Scenario, first: Bool) -> [Step] {
        let mac = "MacBook Pro", lan = "192.168.1.24:47800"
        let reply = "\(lan) · answered, key AAAAAAAA after 0.4 s"
        let answered = Step(after: .seconds(1.5), kind: .sending) { .running(.code) }
        func comparing(_ seconds: TimeInterval) -> Step {
            Step(after: .milliseconds(820), kind: .comparing) { .comparing(code: "035 223", deadline: .now.addingTimeInterval(seconds)) }
        }
        func failing(after: Duration, _ error: any Error, _ probe: [String]) -> Step {
            Step(after: after, kind: .failed) { .failed(await PairingFailure(error, macName: mac).withProbe(probe)) }
        }
        func refused(_ status: Int, _ code: ErrorCode, retryAfter: Double? = nil) -> any Error {
            RemoteFailure(status: status, error: APIError(code: code, message: "", retryable: retryAfter != nil), retryAfter: retryAfter)
        }
        let paired = Step(after: .seconds(3.4), kind: .paired) { .paired(sampleMac) }
        switch (scenario, first) {
        case (.closed, true):
            return [failing(after: .seconds(2.6), URLError(.cannotConnectToHost),
                            ["100.101.12.4:47800 · unreachable (URLError -1004) after 1.3 s", "\(lan) · unreachable (URLError -1004) after 1.3 s"])]
        case (.localnet, true):
            return [failing(after: .seconds(1.9), LocalNetworkDenied(), ["\(lan) · failed (Local Network denied) after 1.9 s"])]
        case (.tls, true):
            return [failing(after: .seconds(1.2), URLError(.secureConnectionFailed, userInfo: ["_kCFStreamErrorCodeKey": -9802]),
                            ["\(lan) · failed (URLError -1200) after 1.2 s"])]
        case (.ratelimit, true):
            return [answered, failing(after: .milliseconds(820), refused(429, .rateLimited, retryAfter: 60), [reply])]
        case (.mismatch, true):
            return [answered, comparing(60), failing(after: .seconds(3.4), refused(403, .sasMismatch), [reply])]
        case (.declined, true):
            return [answered, comparing(60), failing(after: .seconds(3.4), refused(403, .declined), [reply])]
        case (.timeout, true):
            return [answered, comparing(14), failing(after: .seconds(14.6), refused(408, .confirmTimeout), [reply])]
        default:
            return [answered, comparing(60), paired]
        }
    }

    private static var sampleMac: PairedMac {
        let base = URL(string: "https://100.101.12.4:47800") ?? URL(filePath: "/")
        return PairedMac(endpoint: Endpoint(macID: "demo-mac", baseURL: base, serverKeyHash: "", name: "MacBook Pro"),
                         deviceID: "demo-device", deviceName: "iPhone")
    }
}

/// The camera's stand-in: a Mac showing its pairing code, close up. A beat after the camera runs it finds the code and
/// reports its corners as the scanner does; running again after the lens let go, it has lost the code and finds it anew.
struct PairingDemoCamera: View {
    let frozen: Bool
    let found: (ScannedCode) -> Void
    let moved: (CGRect, UUID) -> Void
    let lost: (String) -> Void
    @State private var code: CGRect = .zero
    @State private var bounds: CGRect = .zero
    @State private var warned = false

    var body: some View {
        // An overlay, so the display (wider than a phone, as a camera close to a Mac sees it) can't widen the screen.
        LinearGradient(colors: [Color(white: 0.16), Color(white: 0.04)], startPoint: .top, endPoint: .bottom)
            .overlay {
                display.offset(x: -14, y: 96)
            }
            .clipped()
            .ignoresSafeArea()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds = $0 }
        .task(id: frozen) { await scan() }
        .accessibilityHidden(true)
    }

    private var display: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(LinearGradient(colors: [Color(red: 0.27, green: 0.33, blue: 0.48), Color(red: 0.06, green: 0.07, blue: 0.11)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            sheet
        }
        .padding(12)
        .background(Color(white: 0.02), in: RoundedRectangle(cornerRadius: 20))
        .frame(width: 560, height: 540)
    }

    private var sheet: some View {
        VStack(spacing: 4) {
            Text("Scan with your iPhone").font(.system(size: 16, weight: .semibold))
            Text("Use the Camera or Side A Remote.").font(.system(size: 12)).foregroundStyle(Color(white: 0.43))
            Group {
                if let qr = PairingDemo.qr {
                    Image(decorative: qr, scale: 1).interpolation(.none).resizable()
                } else {
                    Color.black
                }
            }
            .frame(width: 166, height: 166)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { code = $0 }
            .padding(10)
            .background(.white, in: RoundedRectangle(cornerRadius: 16))
            .padding(.top, 14)
            Spacer()
            HStack {
                Text("Copy Link")
                Spacer()
                Text("Cancel")
            }
            .font(.system(size: 12))
            .padding(18)
        }
        .foregroundStyle(Color(white: 0.11))
        .padding(.top, 26)
        .frame(width: 300, height: 372)
        .background(Color(white: 0.93), in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
    }

    private func scan() async {
        guard !frozen else { return }
        lost(PairingDemo.payload)
        try? await Task.sleep(for: .seconds(1.2))
        guard !Task.isCancelled else { return }
        if PairingDemo.launched == .notsidea, !warned {
            warned = true
            report("https://example.com/menu")
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
        }
        guard PairingDemo.stop != .scanning else { return }
        report(PairingDemo.payload)
    }

    private func report(_ payload: String) {
        let corners = [CGPoint(x: code.minX, y: code.minY), CGPoint(x: code.maxX, y: code.minY),
                       CGPoint(x: code.maxX, y: code.maxY), CGPoint(x: code.minX, y: code.maxY)]
        found(ScannedCode(id: UUID(), payload: payload, corners: corners, bounds: bounds))
    }
}
#endif
