import AVFoundation
import SideARemoteKit
import SideARemoteShared
import SwiftUI
import VisionKit

struct ScannerScreen: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRoot.self) private var root
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var model = LensModel()
    @State private var notSideA = 0
    @State private var showsNotSideA = false
    @State private var wrong = LensCopy.notACode
    @State private var torch = false
    @State private var scannerFailed = false
    @State private var otherTailnet: OtherTailnet?
    @State private var identity: OtherTailnet?
    @State private var askingDemo = false
    /// A pasted link, asked about on the screen a link from outside opens.
    @State private var pasted: PairingTarget?
    var title: String?

    private var scanning: Bool { model.stage == .scanning }
    /// A pasted link is asked about over the camera, which reads nothing meanwhile.
    private var asking: Bool { pasted != nil || askingDemo }
    private var aiming: Bool { scanning && !asking }
    private var mode: ScannerMode {
        #if DEBUG
        if let mode = PairingDemo.scanner { return mode }
        if Self.demoCamera { return .camera }
        #endif
        return ScannerMode(supported: DataScannerViewController.isSupported, failed: scannerFailed, access: access)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                switch mode {
                case .camera:
                    camera
                    LensScreen(model: model, camera: true, hintShown: !showsNotSideA, back: back, finish: finish)
                        // Kept in the layout while locked, as the hint is: the lens is offset from the viewfinder.
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if model.stage.aims {
                                PasteLink(paste: paste)
                                    .padding(.bottom, Space.l)
                                    .opacity(scanning ? 1 : 0)
                                    .disabled(!scanning)
                            }
                        }
                case .asking:
                    Color.clear.task {
                        _ = await AVCaptureDevice.requestAccess(for: .video)
                        access = AVCaptureDevice.authorizationStatus(for: .video)
                    }
                case .refused, .failed, .unavailable:
                    ContentUnavailableView {
                        Label(mode.title, systemImage: "camera")
                    } description: {
                        Text(mode.detail)
                    } actions: {
                        PasteLink(paste: paste).controlSize(.large)
                        if mode == .refused {
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                            }
                            .buttonStyle(.borderless)
                        } else if mode == .failed {
                            Button("Try Again") { scannerFailed = false }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if showsNotSideA {
                    Text(wrong)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, Space.m)
                        .padding(.vertical, Space.s)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.bottom, 120)
                        .transition(.opacity)
                        .task(id: notSideA) {
                            try? await Task.sleep(for: .seconds(2))
                            withAnimation(Motion.smooth(reduceMotion)) { showsNotSideA = false }
                        }
                }
            }
            .navigationTitle(scanning ? title ?? "" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") {
                        model.close(commit)
                        dismiss()
                    }
                }
                if scanning, mode == .camera, Torch.available {
                    ToolbarItem(placement: .primaryAction) {
                        Button(torch ? "Turn Off Light" : "Turn On Light", systemImage: torch ? "flashlight.on.fill" : "flashlight.off.fill") {
                            torch.toggle()
                        }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
        .sensoryFeedback(.warning, trigger: notSideA)
        .onChange(of: torch, initial: false) { _, on in Torch.set(on) }
        .onChange(of: aiming) { _, aiming in if !aiming, torch { torch = false } }
        .onDisappear {
            if torch { Torch.set(false) }
            model.close(commit)
        }
        .alert(otherTailnet?.title ?? "", isPresented: Binding { otherTailnet != nil } set: { if !$0 { otherTailnet = nil } },
               presenting: otherTailnet) { warning in
            Button("Pair Anyway") {
                otherTailnet = nil
                pair(warning.invitation)
            }
            Button("Cancel", role: .cancel) { model.release() }
        } message: { _ in
            Text(OtherTailnet.message)
        }
        .alert(identity?.title ?? "", isPresented: Binding { identity != nil } set: { if !$0 { identity = nil } },
               presenting: identity) { warning in
            Button("Pair Anyway", role: .destructive) {
                identity = nil
                proceed(warning.invitation)
            }
            Button("Cancel", role: .cancel) { model.release() }
        }
        .fullScreenCover(item: $pasted) { target in
            PairingScreen(invitation: target.invitation, paired: { dismiss() })
        }
        .demoConfirmation(isPresented: $askingDemo) {
            root.openDemo(review: true)
            dismiss()
        }
        .onChange(of: askingDemo) { _, asking in if !asking, !scanning, model.run == nil { model.release() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { access = AVCaptureDevice.authorizationStatus(for: .video) }
        }
    }

    /// The camera, kept out of SwiftUI's updates: only whether it runs or holds its last frame reaches it.
    @ViewBuilder
    private var camera: some View {
        #if DEBUG
        if Self.demoCamera {
            PairingDemoCamera(frozen: model.frozen || asking, found: found, moved: model.follow, lost: model.lost)
        } else {
            liveCamera
        }
        #else
        liveCamera
        #endif
    }

    private var liveCamera: some View {
        QRScanner(frozen: model.frozen || asking, found: found, moved: model.follow, lost: model.lost, started: { model.haptics.prepare(after: .scanning) },
                  failed: { scannerFailed = true })
            .equatable()
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }

    private static var demoCamera: Bool {
        #if DEBUG
        PairingDemo.camera
        #else
        false
        #endif
    }

    private func found(_ code: ScannedCode) {
        // The camera keeps reading the code behind an alert; a re-read must not skip its Pair Anyway.
        guard aiming, identity == nil, otherTailnet == nil, code.payload != model.spent else { return }
        if let url = URL(string: code.payload), ReviewDemo.matches(url) {
            lock(code)
            guard root.action(for: url) == .openDemo else { return askingDemo = true }
            root.openDemo(review: true)
            return dismiss()
        }
        guard let url = URL(string: code.payload), let invitation = PairingLink.invitation(url) else {
            if !showsNotSideA { refuse(LensCopy.notACode) }
            return
        }
        lock(code)
        if let warning = PairedMac.identityWarning(invitation) {
            identity = OtherTailnet(invitation: invitation, title: warning)
            return
        }
        proceed(invitation)
    }

    /// A pasted link does what the same link does when it is tapped: "Pair with X?" first, then the code to compare.
    private func paste(_ text: String) {
        guard aiming else { return }
        switch PairingLink.pasted(text).map(root.action(for:)) ?? LinkAction.none {
        case .pair(let invitation): pasted = PairingTarget(invitation: invitation)
        case .confirmDemo: askingDemo = true
        case .openDemo:
            root.openDemo(review: true)
            dismiss()
        case .deep, .none: refuse(LensCopy.notALink)
        }
    }

    private func refuse(_ words: String) {
        wrong = words
        notSideA += 1
        withAnimation(Motion.smooth(reduceMotion)) { showsNotSideA = true }
        AccessibilityNotification.Announcement(words).post()
    }

    private func lock(_ code: ScannedCode) {
        guard let rect = LensGeometry.lock(code.corners, in: code.bounds) else { return }
        if showsNotSideA { showsNotSideA = false }
        model.lock(rect, id: code.id, payload: code.payload)
    }

    private func proceed(_ invitation: PairingClient.Invitation) {
        let name = invitation.macName ?? "This Mac"
        if otherTailnet == nil, let other = PairedMac.otherTailnet(invitation) {
            otherTailnet = OtherTailnet(invitation: invitation, title: "\(name) is on a different tailnet from \(other.displayName).")
            return
        }
        pair(invitation)
    }

    private func pair(_ invitation: PairingClient.Invitation) {
        model.begin(.make(invitation), replacing: PairedMac.matching(invitation))
    }

    private func back() {
        model.release()
    }

    private func finish(_: PairedMac) {
        model.handOver(commit)
        dismiss()
    }

    private func commit(_ mac: PairedMac) {
        #if DEBUG
        if model.run?.scripted == true { return }
        #endif
        withAnimation(Motion.smooth(reduceMotion)) { root.paired(mac) }
    }
}

/// What the scanner shows: the camera, or why it can't and the way to pair without it.
enum ScannerMode: Equatable {
    case camera, asking, refused, failed, unavailable

    init(supported: Bool, failed: Bool, access: AVAuthorizationStatus) {
        self = switch (supported, access) {
        // Screen Time or a profile holds the camera back: this app's page in Settings has no switch for it.
        case (false, _), (_, .restricted): .unavailable
        case (_, .denied): .refused
        case (_, .notDetermined): .asking
        default: failed ? .failed : .camera
        }
    }

    var title: String {
        switch self {
        case .refused: "Camera Access Is Off"
        case .failed: "The Camera Isn't Working"
        case .camera, .asking, .unavailable: "Can't Scan Here"
        }
    }

    var detail: String {
        self == .refused ? "Turn on the camera in Settings, or copy the link on your Mac and paste it here."
            : "Copy the link on your Mac and paste it here."
    }
}

/// The system's Paste: the pasteboard is read only when it is tapped, so iOS asks nothing first.
private struct PasteLink: View {
    let paste: @MainActor (String) -> Void

    var body: some View {
        // The system may call back off the main thread, which a main-actor closure would trap on.
        PasteButton(payloadType: PastedLink.self) { @Sendable [paste] pasted in
            guard let text = pasted.first?.text else { return }
            Task { @MainActor in paste(text) }
        }
        .buttonBorderShape(.capsule)
        .accessibilityHint("Pairs with the link copied on your Mac")
    }
}

/// A link copied as text (Copy Link on the Mac) or as a URL (Safari, Messages).
nonisolated struct PastedLink: Transferable {
    let text: String

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (text: String) in PastedLink(text: text) })
        ProxyRepresentation(importing: { (url: URL) in PastedLink(text: url.absoluteString) })
    }
}

struct OtherTailnet: Identifiable {
    let invitation: PairingClient.Invitation
    let title: String
    var id: String { title }
    static let message = "Your \(ThisDevice.kind) reaches one tailnet at a time, so only one of them will connect."
}

private enum Torch {
    static var available: Bool { AVCaptureDevice.default(for: .video)?.hasTorch == true }

    static func set(_ on: Bool) {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch, (try? device.lockForConfiguration()) != nil else { return }
        device.torchMode = on ? .on : .off
        device.unlockForConfiguration()
    }
}

/// A code the camera sees: its four corners and the window they're in, both in window points.
struct ScannedCode {
    let id: UUID
    let payload: String
    let corners: [CGPoint]
    let bounds: CGRect
}

/// VisionKit's scanner, without its guidance text or highlights: the lens draws the corners. Equatable on `frozen`
/// alone, so SwiftUI leaves the camera be while the lens animates over it.
private struct QRScanner: UIViewControllerRepresentable, Equatable {
    let frozen: Bool
    let found: (ScannedCode) -> Void
    let moved: (CGRect, UUID) -> Void
    let lost: (String) -> Void
    let started: () -> Void
    let failed: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.frozen == rhs.frozen }

    func makeUIViewController(context: Context) -> CameraController {
        CameraController(found: found, moved: moved, lost: lost, started: started, failed: failed)
    }

    func updateUIViewController(_ controller: CameraController, context: Context) {
        controller.set(frozen: frozen)
    }
}

/// Holds the scanner and, once the code is locked, a snapshot of its last frame over it while the camera is stopped.
private final class CameraController: UIViewController, DataScannerViewControllerDelegate {
    nonisolated deinit {}

    private let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
                                                    recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: true,
                                                    isPinchToZoomEnabled: true, isGuidanceEnabled: false, isHighlightingEnabled: false)
    private var still: UIView?
    private let found: (ScannedCode) -> Void
    private let moved: (CGRect, UUID) -> Void
    private let lost: (String) -> Void
    private let started: () -> Void
    private let failed: () -> Void
    private var tracked: [UUID: String] = [:]

    init(found: @escaping (ScannedCode) -> Void, moved: @escaping (CGRect, UUID) -> Void, lost: @escaping (String) -> Void,
         started: @escaping () -> Void, failed: @escaping () -> Void) {
        self.found = found; self.moved = moved; self.lost = lost; self.started = started; self.failed = failed
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        addChild(scanner)
        scanner.view.frame = view.bounds
        scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scanner.view)
        scanner.didMove(toParent: self)
        scanner.delegate = self
    }

    func set(frozen: Bool) {
        if frozen { freeze() } else { run() }
    }

    private func run() {
        still?.removeFromSuperview()
        still = nil
        guard !scanner.isScanning else { return }
        // Stopping forgot the items without removing them; running again finds them anew.
        tracked.removeAll()
        do {
            try scanner.startScanning()
            started()
        } catch {
            // Not during SwiftUI's update that asked for it.
            Task { @MainActor [failed] in failed() }
        }
    }

    /// The frame the code was locked on stays behind the lens, blurred, and the camera stops: nothing more to read.
    private func freeze() {
        guard still == nil else { return }
        if let snapshot = scanner.view.snapshotView(afterScreenUpdates: false) {
            snapshot.frame = view.bounds
            snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(snapshot)
            still = snapshot
        }
        scanner.stopScanning()
    }

    private func code(_ item: RecognizedItem) -> ScannedCode? {
        guard case .barcode(let barcode) = item, let payload = barcode.payloadStringValue else { return nil }
        let bounds = item.bounds
        let corners = [bounds.topLeft, bounds.topRight, bounds.bottomRight, bounds.bottomLeft].map { scanner.view.convert($0, to: nil) }
        return ScannedCode(id: item.id, payload: payload, corners: corners, bounds: view.window?.bounds ?? view.bounds)
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        for item in addedItems {
            guard let code = code(item) else { continue }
            tracked[code.id] = code.payload
            found(code)
        }
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        for item in updatedItems {
            guard let code = code(item), let rect = LensGeometry.lock(code.corners, in: code.bounds) else { continue }
            moved(rect, code.id)
        }
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didRemove removedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        for item in removedItems {
            if let payload = tracked.removeValue(forKey: item.id) { lost(payload) }
        }
    }

    func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
        failed()
    }
}

/// A pairing link in exactly the Mac's two forms, `sidea-remote://pair#…` and `https://getsidea.com/pair#…`, carrying
/// the Mac's key hash: without one the connection can't be pinned, and the 6 digits alone could be ground by a
/// machine in the middle.
enum PairingLink {
    static func isForm(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased(), host = url.host()?.lowercased()
        let form = (scheme == "sidea-remote" && host == "pair" && ["", "/"].contains(url.path()))
            || (scheme == "https" && host == "getsidea.com" && ["/pair", "/pair/"].contains(url.path()))
        return form && url.user() == nil && url.port == nil && url.query() == nil
    }

    /// Pasted text as the link it is. One copied out of a terminal comes with the line breaks it was wrapped at, and no
    /// link has white space of its own.
    static func pasted(_ text: String) -> URL? { URL(string: String(text.prefix(longest).filter { !$0.isWhitespace })) }

    /// Several times the longest link a computer makes.
    private static let longest = 4096

    static func invitation(_ url: URL) -> PairingClient.Invitation? {
        guard isForm(url), let invitation = PairingClient.Invitation(url: url), !invitation.fp.isEmpty,
              !invitation.code.isEmpty, invitation.addresses.allSatisfy({ !$0.hasPrefix(":") }) else { return nil }
        return invitation
    }
}
