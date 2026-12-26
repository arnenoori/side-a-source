import Foundation
import Network
import Observation
import os
import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import UIKit

@Observable
final class PairingRun {
    nonisolated deinit {}

    /// Reaching the Mac settles its key in the same hello, so there is no separate step for the key.
    enum Step {
        /// Saying hello to each address in turn.
        case reaching
        /// The Mac answered; posting the code.
        case code
        /// Putting a pairing the keychain refused into it again.
        case saving
    }

    enum Phase: Equatable {
        case running(Step)
        case comparing(code: String, deadline: Date)
        case paired(PairedMac)
        case failed(PairingFailure)
    }

    let invitation: PairingClient.Invitation
    private(set) var phase: Phase = .running(.reaching)
    private(set) var reportedName: String?
    /// What the computer said it is in its hello; until it answers, what the pairing being replaced says, else a Mac.
    private(set) var host: HostOS = .macos
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The pairing this one replaces, kept so Try Again replaces it too.
    @ObservationIgnored private var replacing: PairedMac?
    @ObservationIgnored private var pending: (client: PairingClient, attempt: PairingClient.Attempt)?
    @ObservationIgnored private var unsaved: PairingClient.Paired?

    init(invitation: PairingClient.Invitation) { self.invitation = invitation }

    var macName: String { invitation.macName ?? reportedName ?? Self.address(invitation) }

    /// What to call the Mac before it has answered.
    static func name(_ invitation: PairingClient.Invitation) -> String { invitation.macName ?? address(invitation) }

    private static func address(_ invitation: PairingClient.Invitation) -> String {
        invitation.address.split(separator: ":").first.map(String.init) ?? invitation.address
    }

    /// What the Mac will call this iPhone. Without the user-assigned device name entitlement iOS
    /// says "iPhone", and the Mac adds the model.
    static var deviceName: String { UIDevice.current.name }

    func start(replacing old: PairedMac? = nil) {
        task?.cancel()
        if let old {
            replacing = old
            host = old.endpoint.kind
        }
        if let unsaved {
            phase = .running(.saving)
            task = Task { keep(unsaved) }
            return
        }
        phase = .running(.reaching)
        #if DEBUG
        if let script {
            attempts += 1
            let beats = script(attempts)
            task = Task { await play(beats) }
            return
        }
        #endif
        task = Task { [replacing] in await run(replacing: replacing) }
    }

    func cancel() {
        task?.cancel()
        if let (client, attempt) = pending {
            pending = nil
            Task { await client.cancel(attempt: attempt) }
        }
    }

    /// A run for `invitation`. In a debug build's pairing demo it plays the demo's scenario instead of reaching a Mac.
    static func make(_ invitation: PairingClient.Invitation) -> PairingRun {
        let run = PairingRun(invitation: invitation)
        #if DEBUG
        run.script = PairingDemo.script(for: invitation)
        #endif
        return run
    }

    #if DEBUG
    /// A step of a scripted run: after `after`, the run takes `phase`.
    struct Beat {
        let after: Duration
        let phase: () async -> Phase
    }

    /// What a scripted run does on attempt `n`, from 1: the simulator has no camera and no Mac to reach.
    typealias Script = (Int) -> [Beat]

    @ObservationIgnored var script: Script?
    @ObservationIgnored private var attempts = 0
    var scripted: Bool { script != nil }

    private func play(_ beats: [Beat]) async {
        for beat in beats {
            try? await Task.sleep(for: beat.after)
            guard !Task.isCancelled else { return }
            phase = await beat.phase()
        }
    }
    #endif

    private func run(replacing old: PairedMac?) async {
        let info = ClientInfo.current
        let device = DeviceInfo(name: Self.deviceName, model: Self.model, system: "iOS \(UIDevice.current.systemVersion)",
                                app: info.version, build: info.build, capabilities: info.capabilities)
        let keys = invitation.macID.flatMap(DeviceKeys.create(for:))
        if keys == nil { RemoteLog.error(.pairing, "pairing without device keys") }
        let client = PairingClient(invitation: invitation, device: device, replaces: PairedMac.replacedDevice(invitation, current: old),
                                   confirmKey: keys?.confirm, unlockKey: keys?.unlock)
        RemoteLog.log(.pairing, "start \(invitation.addresses.joined(separator: ", "))"
                      + " replacing \(old == nil ? "none" : "a pairing")")
        do {
            // Reaching the Mac and settling its key spend nothing; check versions before the code is posted.
            let probe = try await client.probe(info: info)
            reportedName = probe.hello.mac.name.isEmpty ? nil : probe.hello.mac.name
            host = probe.hello.mac.kind
            if let failure = PairingFailure(probe.hello, macName: macName, clientBuild: info.build) {
                phase = .failed(failure)
                return
            }
            phase = .running(.code)
            let attempt = try await client.start(probe)
            pending = (client, attempt)
            phase = .comparing(code: PairingTranscript.display(attempt.comparisonCode),
                               deadline: Date(timeIntervalSince1970: min(attempt.pending.expiresAt, Date.now.timeIntervalSince1970 + 60)))
            let paired = try await client.wait(attempt)
            pending = nil
            keep(paired)
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
        } catch {
            let spent = pending != nil
            pending = nil
            RemoteLog.error(.pairing, "failed: \(KitLog.describe(error))")
            let failure = await PairingFailure(error, macName: macName, host: host, codeSpent: spent)
            phase = .failed(failure.withProbe(client.probeLog.lines))
        }
    }

    /// Paired is only announced once every credential is in the keychain.
    private func keep(_ paired: PairingClient.Paired) {
        do {
            let saved = try PairedMac.save(paired, deviceName: Self.deviceName, tailnet: invitation.tailnet)
            if let macID = invitation.macID { DeviceKeys.promote(for: macID) }
            phase = .paired(saved)
            unsaved = nil
            RemoteLog.log(.pairing, "paired with \(paired.endpoint.name), push key \(paired.pushKey == nil ? "no" : "yes")")
        } catch {
            RemoteLog.error(.pairing, "keychain refused the pairing")
            unsaved = paired
            phase = .failed(PairingFailure(.saving, title: "Couldn't save the pairing on this \(ThisDevice.kind).", primary: .tryAgain))
        }
    }

    private static var model: String {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

struct PairingFailure: Equatable {
    enum Action: Equatable {
        case tryAgain, scanAgain, scanNewCode, openTailscale, openSettings, appStore
    }

    /// What went wrong, which picks the symbol and whether the addresses tried are worth showing.
    enum Kind: CaseIterable {
        /// No address answered.
        case unreachable, localNetwork, tailscale
        /// An address answered, but not over the pinned key, or not as Side A.
        case insecure, notSideA
        /// The Mac that answered isn't the one that showed the code.
        case wrongMac
        /// The Mac answered and refused: the code, the user on the Mac, or the comparison.
        case refused, declined, mismatch, expired, wait, update, remoteOff
        case saving, other

        /// The addresses tried say something only when the Mac couldn't be reached or didn't answer as Side A; an
        /// answer from the Mac (the codes didn't match, nobody clicked Pair) says it all in the title.
        var showsProbe: Bool {
            switch self {
            case .unreachable, .localNetwork, .tailscale, .insecure, .notSideA, .other: true
            default: false
            }
        }

        var symbol: String {
            switch self {
            case .unreachable: "laptopcomputer.slash"
            case .localNetwork: "wifi.exclamationmark"
            case .tailscale: "network.slash"
            case .insecure: "lock.slash"
            case .notSideA: "questionmark.square.dashed"
            case .wrongMac: "exclamationmark.shield"
            case .refused: "qrcode"
            case .declined: "hand.raised"
            case .mismatch: "xmark.shield"
            case .expired: "hourglass"
            case .wait: "timer"
            case .update: "arrow.down.circle"
            case .remoteOff: "antenna.radiowaves.left.and.right.slash"
            case .saving: "lock.trianglebadge.exclamationmark"
            case .other: "exclamationmark.triangle"
            }
        }
    }

    var kind: Kind
    var title: String
    var detail: String?
    var primary: Action
    var secondary: Action?
    var retryAfter: Double?

    init(_ kind: Kind, title: String, detail: String? = nil, primary: Action, secondary: Action? = nil, retryAfter: Double? = nil) {
        self.kind = kind; self.title = title; self.detail = detail; self.primary = primary; self.secondary = secondary; self.retryAfter = retryAfter
    }

    /// `host`: what the computer said it is in its hello; a Mac until it answers.
    init(_ error: any Error, macName mac: String, host: HostOS = .macos, codeSpent: Bool = false) async {
        if error is ServerKeyChanged || error is PairingClient.WrongMac {
            self.init(.wrongMac, title: "This isn't the \(host.noun) that showed the code.", primary: .scanAgain)
        } else if error is LocalNetworkDenied {
            self.init(.localNetwork, title: "Allow Local Network for Side A Remote to reach \(mac).", primary: .openSettings, secondary: .tryAgain)
        } else if let failure = error as? RemoteFailure {
            self = Self.remote(failure, mac: mac, host: host)
        } else if let error = error as? URLError {
            self = await Self.network(error, mac: mac, computer: host)
            if codeSpent, primary == .tryAgain { primary = .scanNewCode }
        } else if error is DecodingError {
            self.init(.notSideA, title: "Something other than Side A answers at this address.", primary: .scanAgain)
        } else {
            self.init(.other, title: "Pairing didn't finish.", detail: error.localizedDescription, primary: .tryAgain)
        }
    }

    init?(_ hello: Hello, macName mac: String, clientBuild: Int) {
        switch hello.needsUpdate(clientBuild: clientBuild) {
        case .client: self.init(.update, title: "Update Side A Remote to pair with this \(hello.mac.kind.noun).", primary: .appStore)
        case .mac: self.init(.update, title: "Update Side A on \(hello.mac.kind.your(mac)).", primary: .tryAgain)
        case nil:
            guard !hello.remoteOn else { return nil }
            self.init(.remoteOff, title: "Turn on Remote in Side A on \(mac).", primary: .tryAgain)
        }
    }

    /// The addresses tried and what each did, under Details, where `kind` says they help.
    func withProbe(_ lines: [String]) -> Self {
        guard kind.showsProbe, !lines.isEmpty else { return self }
        var failure = self
        failure.detail = ([detail].compactMap { $0 } + lines).joined(separator: "\n")
        return failure
    }

    private static func remote(_ failure: RemoteFailure, mac: String, host: HostOS) -> Self {
        switch failure.error.code {
        case .noPairing:
            Self(.refused, title: host.isMac ? "Click Pair iPhone on your Mac, then scan the new code."
                 : "On \(mac), run “sidead pair”, then scan the new code.", primary: .scanNewCode)
        case .badCode:
            Self(.refused, title: "Scan the current code on \(host.your(mac)).", primary: .scanNewCode)
        case .codeExpired:
            Self(.expired, title: "This code has expired.", primary: .scanNewCode)
        case .codeBusy:
            Self(.refused, title: "Another device used this code at the same time.", primary: .scanNewCode)
        case .declined:
            Self(.declined, title: "Pairing was cancelled on \(mac).", primary: .scanNewCode)
        case .sasMismatch:
            Self(.mismatch, title: "The codes didn't match, so pairing stopped.", primary: .scanNewCode)
        case .confirmTimeout:
            Self(.expired, title: host.isMac ? "Nobody clicked Pair on \(mac)." : "Nobody confirmed the pairing on \(mac).", primary: .scanNewCode)
        case .rateLimited:
            Self(.wait, title: "Too many tries. Wait a minute.", primary: .tryAgain, retryAfter: failure.retryAfter ?? 60)
        case .upgradeClient:
            Self(.update, title: "Update Side A Remote to pair with this \(host.noun).", primary: .appStore)
        case .upgradeMac:
            Self(.update, title: "Update Side A on \(host.your(mac)).", primary: .tryAgain)
        case .remoteOff:
            Self(.remoteOff, title: "Turn on Remote in Side A on \(mac).", primary: .tryAgain)
        default:
            Self(.refused, title: failure.error.message, primary: .tryAgain)
        }
    }

    private static func network(_ error: URLError, mac: String, computer: HostOS) async -> Self {
        let host = error.failingURL?.host() ?? ""
        switch error.code {
        case .cancelled:
            return Self(.wrongMac, title: "This isn't the \(computer.noun) that showed the code.", primary: .scanAgain)
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
            let stream = error.userInfo["_kCFStreamErrorCodeKey"] as? Int
            return Self(.insecure, title: "Couldn't connect securely to \(mac).",
                        detail: "TLS error \(error.code.rawValue)\(stream.map { " (\($0))" } ?? "")", primary: .tryAgain)
        case .cannotConnectToHost:
            return Self(.unreachable, title: "\(computer.isMac ? "Open Side A" : "Start sidead") on \(mac) and try again.", primary: .tryAgain)
        default:
            if LocalNetwork.denied(error) {
                return Self(.localNetwork, title: "Allow Local Network for Side A Remote to reach \(mac).", primary: .openSettings, secondary: .tryAgain)
            }
            if Tailscale.isTailnet(host), Tailscale.installed, await !Tailscale.vpnUp() {
                return Self(.tailscale, title: "Turn on Tailscale on this \(ThisDevice.kind).", primary: .openTailscale, secondary: .tryAgain)
            }
            // macOS's firewall drops LAN connections to an app it doesn't know, silently: a timeout, not a refusal.
            if error.code == .timedOut, !Tailscale.isTailnet(host) {
                return Self(.unreachable, title: computer.isMac
                                ? "Couldn't reach \(mac). Check that your Mac's firewall allows Side A, or open Settings › iPhone on your Mac."
                                : "Couldn't reach \(mac). Check that its firewall allows Side A.",
                            primary: .tryAgain)
            }
            return Self(.unreachable, title: "Couldn't reach \(mac).", detail: error.localizedDescription, primary: .tryAgain)
        }
    }
}

extension PairingFailure.Action {
    var title: String {
        switch self {
        case .tryAgain: "Try Again"
        case .scanAgain: "Scan Again"
        case .scanNewCode: "Scan New Code"
        case .openTailscale: "Open Tailscale"
        case .openSettings: "Open Settings"
        case .appStore: "App Store"
        }
    }
}

/// Local Network privacy (TN3179): a connection to the Wi-Fi refused by the system rather than by the Mac.
enum LocalNetwork {
    /// The failed path's description is the only place iOS says the user turned Local Network off.
    static func denied(_ error: URLError) -> Bool {
        guard let path = error.userInfo["_NSURLErrorNWPathKey"] else { return false }
        return String(describing: path).localizedCaseInsensitiveContains("local network prohibited")
    }
}

enum Tailscale {
    static let app = URL(string: "tailscale://")!
    static let appStore = URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!

    static var installed: Bool { UIApplication.shared.canOpenURL(app) }

    static func isTailnet(_ host: String) -> Bool {
        if host.hasSuffix(".ts.net") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    /// A VPN interface shows on the path as `.other`.
    static func vpnUp() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let answered = OSAllocatedUnfairLock(initialState: false)
            monitor.pathUpdateHandler = { path in
                guard answered.withLock({ done in defer { done = true }; return !done }) else { return }
                monitor.cancel()
                continuation.resume(returning: path.availableInterfaces.contains { $0.type == .other })
            }
            monitor.start(queue: .global(qos: .userInitiated))
        }
    }
}
