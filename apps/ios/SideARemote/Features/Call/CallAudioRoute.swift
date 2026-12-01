import AVFoundation
import Observation
import SideARemoteShared

/// Where the call's audio goes, read from the audio session while the call screen is up, and the other places it could
/// go: a Bluetooth headset, wired headphones or a car. With none of those, the Speaker control is the plain toggle it
/// always was.
@Observable
final class CallAudioRoute {
    nonisolated deinit {}

    static let shared = CallAudioRoute()

    struct Device: Hashable, Identifiable {
        enum Kind: Hashable { case bluetooth, wired, car }

        let id: String
        let name: String
        let kind: Kind

        var symbol: String {
            switch kind {
            case .bluetooth: name.localizedCaseInsensitiveContains("AirPods") ? "airpods" : "headphones"
            case .wired: "headphones"
            case .car: "car.fill"
            }
        }
    }

    /// Headsets and the like the call could use. Empty: only this device's own microphone and speakers.
    private(set) var devices: [Device] = []
    /// The one the call uses now; nil when it's this device's own.
    private(set) var using: Device?
    #if DEBUG
    /// `--call-stage bluetooth`: a headset on a simulator, which has none.
    @ObservationIgnored var staged: Device?
    #endif

    func refresh() {
        #if DEBUG
        if let staged {
            devices = [staged]
            using = staged
            return
        }
        #endif
        let session = AVAudioSession.sharedInstance()
        let found = (session.availableInputs ?? []).compactMap(Self.device)
        let output = session.currentRoute.outputs.first.flatMap { port in Self.kind(port.portType).map { _ in port } }
        let current = output.flatMap { port in found.first { $0.kind == Self.kind(port.portType) } }
        if found != devices { devices = found }
        if current != using { using = current }
    }

    /// Follows route changes for as long as the caller's task runs.
    func follow() async {
        refresh()
        for await _ in NotificationCenter.default.notifications(named: AVAudioSession.routeChangeNotification).map({ _ in () }) {
            refresh()
        }
    }

    /// The call's microphone and, with it, its ear: the headset's, or this device's own (nil).
    func prefer(_ device: Device?) {
        let session = AVAudioSession.sharedInstance()
        let port = device.flatMap { device in session.availableInputs?.first { $0.uid == device.id } }
            ?? session.availableInputs?.first { $0.portType == .builtInMic }
        do { try session.setPreferredInput(port) } catch {
            RemoteLog.error(.app, "The call's audio route couldn't be set: \(error)")
        }
        refresh()
    }

    private static func device(_ port: AVAudioSessionPortDescription) -> Device? {
        kind(port.portType).map { Device(id: port.uid, name: port.portName, kind: $0) }
    }

    private static func kind(_ type: AVAudioSession.Port) -> Device.Kind? {
        switch type {
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE: .bluetooth
        case .headsetMic, .headphones, .usbAudio: .wired
        case .carAudio: .car
        default: nil
        }
    }
}
