import AppKit
import SideACore
import SideAProtocol
import SwiftUI

struct RemoteSettings: View {
    @Bindable var store: AccountStore
    /// Kept once the question is closed, so its title doesn't change while it goes.
    @State private var unpairing: RemoteDevice?
    @State private var asksToUnpair = false
    @State private var details: DeviceDetails?
    @State private var renewingKey = false
    @State private var startingOver = false
    @State private var firstCode = FirstCode()
    @AppStorage(RemoteController.lanKey) private var lan = false
    @AppStorage(RemoteController.anywhereKey) private var anywhere = true

    @Environment(\.settingsPaneActive) private var paneActive

    private var remote: RemoteController { store.remote }

    var body: some View {
        Form {
            Section {
                RemoteToggle(store: store).settingsRow(.remote)
            }
            if remote.on {
                phones
                onPhone
                ScreenShareSection(share: remote.screen)
                CallsSection(calls: remote.calls, transcription: remote.transcription)
                connection
                tools
            }
        }
        .formStyle(.grouped)
        .settingsAnimation(value: remote.on)
        .task(id: paneActive) {
            guard paneActive else { return }
            // The first look doesn't ask: a window that's opening isn't in sight yet.
            remote.refresh()
            while (try? await Task.sleep(for: .seconds(30))) != nil {
                if SettingsWindow.inSight { remote.refresh() }
            }
        }
        .onChange(of: remote.on) { _, on in
            guard paneActive else { return }
            firstCode.switched(on, nothingPaired: remote.devices.unreadable == nil && remote.devices.devices.isEmpty, prefs: remote.prefs)
        }
        // In another pane by then, it waits for this one.
        .onChange(of: paneActive && remote.pairReadiness == .ready && firstCode.waits) { _, ready in
            if ready, firstCode.opens(prefs: remote.prefs), remote.pairing == nil { remote.beginPairing() }
        }
        .sheet(isPresented: Binding(get: { remote.pairing != nil }, set: { if !$0 { remote.endPairing() } })) {
            PairingSheet(remote: remote)
        }
        .sheet(item: $details) { DeviceSheet(remote: remote, details: $0) }
        .confirmsUnpairing(unpairing, isPresented: $asksToUnpair, from: remote)
        .confirmationDialog("Start over with no paired phones?", isPresented: $startingOver) {
            Button("Start Over", role: .destructive) { remote.resetDevices(); remote.beginPairing() }
        } message: {
            Text(Self.pairAllAgain)
        }
        .confirmationDialog("Make a new security key?", isPresented: $renewingKey) {
            Button("Make New Key", role: .destructive) { remote.makeNewKey() }
        } message: {
            Text(Self.pairAllAgain)
        }
    }

    private static let pairAllAgain = "Every iPhone, iPad and linked computer has to pair again."

    /// What the iPhone answers and needs: the same switches as in Notch, Terminal and General, bound to the same
    /// settings. Each reaches past the phone (the requests reach the notch too, the messages Autopilot, keep awake the
    /// whole Mac), so they sit under Notch's own header or none, never one that says they're the phone's.
    @ViewBuilder private var onPhone: some View {
        Section("Requests") { RequestToggles(store: store, agents: [.claude, .codex]) }
        Section {
            TerminalMessagesToggle(store: store).settingsMirror(.terminalMessages)
            KeepAwakeToggle(keepAwake: store.keepAwake, marksOff: true).settingsMirror(.keepAwake)
        }
    }

    @ViewBuilder private var tools: some View {
        Section {
            HStack {
                Button("Copy Diagnostics") { copyDiagnostics() }
                Spacer()
                Button("Make New Key…") { renewingKey = true }
            }
            .settingsRow(.remoteDiagnostics)
        } footer: {
            // The build and protocol go with Copy Diagnostics.
            if let error = remote.error, error != remote.devices.unreadable { Text(error).foregroundStyle(.red) }
        }
    }

    @ViewBuilder private var phones: some View {
        Section {
            if let unreadable = remote.devices.unreadable {
                LabeledContent {
                    Button("Start Over…") { startingOver = true }
                } label: {
                    Label(unreadable, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            ForEach(remote.devices.phones) { row($0) }
            // The button stands for pairing once Remote is ready; until then the row saying why it can't yet.
            if remote.pairReadiness == .ready { pairRow } else { pairRow.settingsRow(.pairIPhone) }
            if remote.pairReadiness == .ready {
                HStack {
                    Spacer()
                    Button("Pair iPhone or iPad…") { remote.beginPairing() }
                }.settingsRow(.pairIPhone)
            }
        } header: {
            Text("iPhone and iPad")
        }
    }

    private func row(_ device: RemoteDevice) -> some View {
        let rename = { details = DeviceDetails(id: device.id, renaming: true) }
        let unpair = { unpairing = device; asksToUnpair = true }
        return LabeledContent {
            Button { details = DeviceDetails(id: device.id) } label: { Image(systemName: "info.circle").font(.title3) }
                .buttonStyle(.borderless)
                .help("Details")
                .accessibilityLabel("Details for \(device.shownName)")
        } label: {
            Label {
                Text(device.shownName).lineLimit(1).truncationMode(.middle)
                Text(detail(device))
            } icon: {
                Image(systemName: device.kind.symbol)
                    .foregroundStyle(remote.connected[device.id, default: 0] > 0 ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
            }
        }
        .contentShape(.rect)
        .contextMenu {
            Button("Rename…", action: rename)
            Button("Unpair…", role: .destructive, action: unpair)
        }
        .accessibilityAction(named: "Rename", rename)
        .accessibilityAction(named: "Unpair", unpair)
    }

    @ViewBuilder private var pairRow: some View {
        switch remote.pairReadiness {
        case .ready:
            if remote.devices.phones.isEmpty { Label("No iPhone yet", systemImage: "iphone.gen3").foregroundStyle(.secondary) }
        case .starting:
            LabeledContent {
                ProgressView().controlSize(.small).frame(height: 22)
            } label: {
                statusLabel(Text("Starting Remote…"), "iphone.gen3", .secondary).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .keyWaiting:
            statusLabel(Text("Click Allow in the macOS keychain dialog"), "lock.fill", .secondary)
        case .keyBroken:
            LabeledContent {
                Button("Try Again") { remote.tryKeyAgain() }
                    .buttonStyle(.borderedProminent)
                Button("Make New Key…") { renewingKey = true }
            } label: {
                statusLabel(Text("Side A can't use its security key"), "exclamationmark.triangle.fill", .yellow)
            }
        case .noNetwork:
            LabeledContent {
                if !lan { Button("Use Wi-Fi") { remote.setLAN(true) } }
                if remote.relayURL != nil { Button("Use the Relay") { remote.setAnywhere(true) } }
            } label: {
                statusLabel(Text("This Mac can't be reached"), "exclamationmark.triangle.fill", .yellow)
                if lan { Text("It isn't on Wi-Fi.") }
            }
        case .cantListen(let why):
            cantListen(why)
        case .devicesUnreadable:
            EmptyView()
        }
    }

    /// Two of the same name (two phones of one model, say) are told apart by the day each was paired.
    private func detail(_ device: RemoteDevice) -> String {
        let seen = remote.connected[device.id, default: 0] > 0 ? "Connected now" : device.lastSeenAgo.map { "Last seen \($0)" } ?? "Paired, not connected yet"
        let shared = remote.devices.phones.filter { $0.shownName == device.shownName }.count > 1
        let paired = shared ? "Paired \(Date(timeIntervalSince1970: device.created).formatted(date: .abbreviated, time: .omitted))" : nil
        return [device.modelIfNotItsName, seen, paired].compactMap(\.self).joined(separator: " · ")
    }

    @ViewBuilder private var connection: some View {
        let reach = remote.reach
        Section {
            if let way = reach.way {
                statusLabel(Text(way.text), way == .unreachable ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", way == .unreachable ? .yellow : .green)
            }
            if reach.firewall == .asks {
                LabeledContent {
                    Button("Open Firewall Settings") { NSWorkspace.shared.open(Firewall.settings) }
                } label: {
                    statusLabel(Text("macOS Firewall is blocking Side A"), "exclamationmark.triangle.fill", .yellow)
                }
            } else if reach.firewall == .says {
                Label("macOS Firewall blocks direct connections", systemImage: "info.circle").foregroundStyle(.secondary)
            }
            if reach.tailscale != .hidden { tailscaleRow(asks: reach.tailscale == .asks) }
            listenerRow
            if reach.tailscaleOnPhone != .hidden {
                Label("Install Tailscale on your iPhone or iPad and sign in with the same account.", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
            Toggle(isOn: Binding(get: { lan }, set: { remote.setLAN($0) })) {
                Text("Also on this Wi-Fi")
                if lan { Text(remote.boundLAN.first.map { RemoteController.hostPort($0, remote.port) } ?? "No Wi-Fi address yet") }
            }
            .settingsRow(.wifi)
            if remote.relayURL != nil {
                Toggle(isOn: Binding(get: { anywhere }, set: { remote.setAnywhere($0) })) {
                    Text("Reach this Mac from anywhere")
                    if anywhere, let status = relayStatus { Text(status) }
                }
                .settingsRow(.reachAnywhere)
            }
        } header: {
            Text("Connection")
        }
    }

    /// Nil once connected: the section starts with that.
    private var relayStatus: String? {
        switch remote.tunnelStatus {
        case .off, .connected: nil
        case .connecting: "Connecting…"
        case .waiting(let why): why
        }
    }

    @ViewBuilder private func tailscaleRow(asks: Bool) -> some View {
        let status = remote.tailscale
        switch status?.state {
        case nil:
            Label("Checking Tailscale…", systemImage: "ellipsis.circle").foregroundStyle(.secondary)
        case .notInstalled:
            fix("Tailscale isn't installed", "Get Tailscale", URL(string: "https://tailscale.com/download/mac")!)
        case .stopped:
            if asks { fix("Tailscale is off", "Open Tailscale", Self.tailscaleApp) } else { idle("Tailscale is off") }
        case .needsLogin:
            if asks { fix("Sign in to Tailscale", "Open Tailscale", Self.tailscaleApp) } else { idle("Signed out of Tailscale") }
        case .noAddress:
            statusLabel(Text("Tailscale has no address yet"), "clock", .secondary)
        case .ready:
            LabeledContent {
                if let address = remote.boundTailnet.first, remote.listening.values.contains(.ready) {
                    Text(RemoteController.hostPort(address, remote.port)).monospacedDigit().textSelection(.enabled)
                }
            } label: {
                statusLabel(Text("Tailscale"), "checkmark.circle.fill", .green)
                if let login = status?.login { Text(login) }
            }
        }
    }

    @ViewBuilder private var listenerRow: some View {
        if remote.pairReadiness == .ready, !remote.portsRanOut,
           let failure = remote.listening.values.first(where: { $0.failure != nil }) {
            statusLabel(Text(failure == .portInUse ? "Port \(String(remote.port)) is in use by another app" : "Side A couldn't listen: \(failure.failure ?? "")"),
                   "exclamationmark.triangle.fill", .yellow)
        }
    }

    private func cantListen(_ why: String) -> some View {
        LabeledContent {
            Button("Try Again") { remote.tryListening() }
        } label: {
            statusLabel(Text(why), "exclamationmark.triangle.fill", .yellow)
        }
    }

    private func statusLabel(_ text: Text, _ symbol: String, _ color: Color) -> some View {
        Label { text } icon: { Image(systemName: symbol).foregroundStyle(color) }
    }

    private static let tailscaleApp = URL(fileURLWithPath: "/Applications/Tailscale.app")

    private func idle(_ line: String) -> some View { Label(line, systemImage: "circle.dashed").foregroundStyle(.secondary) }

    private func fix(_ line: String, _ button: String, _ url: URL) -> some View {
        LabeledContent {
            Button(button + (url.isFileURL ? "" : " ↗")) { NSWorkspace.shared.open(url) }
        } label: {
            statusLabel(Text(line), "exclamationmark.circle", .secondary)
        }
    }

    /// No tokens, hashes or keys: only what helps tell why a phone can't connect.
    private func copyDiagnostics() {
        var lines = ["Side A Remote · \(remote.on ? "on" : "off") · port \(remote.port) · epoch \(remote.epoch) · \(remote.hello(paired: nil).versionLine)"]
        if let status = remote.tailscale {
            lines.append("Tailscale \(status.version ?? "?") · \(status.state) · addresses \(status.addresses.joined(separator: ", ")) · MagicDNS \(status.dnsName != nil ? "on" : "off") · iPhones \(status.phones.count)")
        }
        lines.append("Listeners: " + remote.listening.map { "\($0.key) \($0.value)" }.sorted().joined(separator: "; "))
        lines.append("Relay tunnel: \(remote.tunnel == nil ? "off" : "\(remote.tunnelStatus)") · streams \(remote.tunnel?.streams ?? 0)")
        lines.append("Devices: \(remote.devices.devices.count) · connected \(remote.connected.values.reduce(0, +)) · key \(remote.keyID?.prefix(8) ?? "none")")
        lines.append("Key access: \(remote.keyAccess)")
        lines.append("Firewall: \(remote.firewall.map { "\($0)" } ?? "unknown")")
        lines += remote.server?.recentErrors ?? []
        lines.append("Log (~/Library/Logs/SideA/remote.log), last \(RemoteLog.kept) lines:")
        lines += RemoteLog.shared.recent
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

/// The pairing code opens by itself once: the first time Remote is switched on in its own pane with nothing paired, as soon
/// as this Mac can be reached. Cancelled, it stays closed until the button is pressed.
struct FirstCode {
    private(set) var waits = false

    mutating func switched(_ on: Bool, nothingPaired: Bool, prefs: RemotePrefs) {
        waits = on && nothingPaired && !prefs.codeOffered
    }

    mutating func opens(prefs: RemotePrefs) -> Bool {
        guard waits else { return false }
        waits = false
        prefs.codeOffered = true
        return true
    }
}

/// Pairing: one fixed-size sheet whose phases crossfade in place, so the window never jumps. The QR is the hero,
/// then the six digits, then the iPhone turning into a check. QR only: typing the code would skip the key pin the QR carries.
struct PairingSheet: View {
    var remote: RemoteController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size = CGSize(width: 440, height: 540)
    /// Asked once the new phone is paired: whether an old one still needs its access.
    @State private var old: RemoteDevice?

    var body: some View {
        let key = old.map { "old-\($0.id)" } ?? remote.pairing.map { Self.key($0.phase) }
        ZStack {
            if let session = remote.pairing {
                Group { if let old { ask(old) } else { phase(session) } }
                    .id(key)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35), value: key)
        .onChange(of: key) {
            let asked = old.map { "\(Self.question($0, among: remote.devices.phones)) \(Self.lastSeen($0))" }
            if let text = asked ?? remote.pairing.flatMap({ Self.announcement($0.phase) }) { AccessibilityNotification.Announcement(text).post() }
        }
    }

    private static func key(_ phase: PairingSession.Phase) -> String {
        switch phase {
        case .code: "code"
        case .confirm(let attempt): "confirm-\(attempt.id)"
        case .pairing, .paired: "done"
        case .stopped(let reason): "stopped-\(reason)"
        }
    }

    static func announcement(_ phase: PairingSession.Phase) -> String? {
        switch phase {
        case .code, .pairing: nil
        case .confirm(let attempt) where attempt.keyMatches:
            "\(attempt.request.device.capabilities.contains(.computer) ? "Link" : "Pair") \(attempt.request.device.shownName)? Does it show \(attempt.comparison.filter(\.isNumber).map(String.init).joined(separator: " "))?"
        case .confirm: "Different security key."
        case .paired(let device): "\(device.kind == .computer ? "Linked" : "Paired") with \(device.shownName)."
        case .stopped(let reason): reason.rawValue
        }
    }

    @ViewBuilder private func phase(_ session: PairingSession) -> some View {
        switch session.phase {
        case .code: code(session)
        case .confirm(let attempt): confirm(session, attempt)
        case .pairing(let attempt): Done(device: attempt.request.device, paired: false) { remote.endPairing() }
        case .paired(let device): Done(device: device, paired: true) {
            old = device.kind == .computer ? nil : remote.devices.outlived()
            if old == nil { remote.endPairing() }
        }
        case .stopped(let reason):
            frame {
                Hero(symbol: Self.symbol(reason), color: Self.warns(reason) ? .orange : .secondary)
                heading(reason.rawValue, Self.advice(reason))
            } buttons: {
                Spacer()
                Button("Close") { remote.endPairing() }.keyboardShortcut(.cancelAction).controlSize(.large)
                Button("Start Again") { session.restart() }.keyboardShortcut(.defaultAction).controlSize(.large).buttonStyle(.borderedProminent)
            }
        }
    }

    static func question(_ old: RemoteDevice, among phones: [RemoteDevice]) -> String {
        let shared = phones.contains { $0.id != old.id && $0.shownName == old.shownName }
        return shared ? "Unpair the old \(old.shownName)?" : "Unpair \(old.shownName)?"
    }

    static func lastSeen(_ old: RemoteDevice) -> String { old.lastSeenAgo.map { "Last seen \($0)." } ?? "It never connected." }

    private func ask(_ old: RemoteDevice) -> some View {
        frame {
            Hero(symbol: old.kind.symbol, color: .secondary)
            heading(Self.question(old, among: remote.devices.phones), Self.lastSeen(old))
        } buttons: {
            Spacer()
            Button("Keep") {
                remote.keep(old.id)
                remote.endPairing()
            }.keyboardShortcut(.cancelAction).controlSize(.large)
            // Never the default: Return mustn't take a phone's access away.
            Button("Unpair", role: .destructive) {
                remote.revoke(old.id)
                remote.endPairing()
            }.controlSize(.large)
        }
    }

    private func frame(@ViewBuilder _ content: () -> some View, @ViewBuilder buttons: () -> some View) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 22) { content() }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            Spacer(minLength: 0)
            Spacer(minLength: 0).frame(maxHeight: 20)
            HStack(spacing: 10) { buttons() }
        }
        .padding(.horizontal, 28)
        .padding(.top, 28)
        .padding(.bottom, 22)
    }

    private func heading(_ title: String, _ detail: String?) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.title2.weight(.semibold)).lineLimit(2)
            if let detail { Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }

    @ViewBuilder private func code(_ session: PairingSession) -> some View {
        frame {
            heading("Scan with your iPhone or iPad", "Use the Camera or Side A Remote.")
            QRCard(link: remote.qrLink, icon: NSApp?.applicationIconImage)
        } buttons: {
            Button("Copy Link") { remote.qrLink.map(SessionStore.copy) }.controlSize(.large)
            Spacer()
            Button("Cancel") { remote.endPairing() }.keyboardShortcut(.cancelAction).controlSize(.large)
        }
    }

    @ViewBuilder private func confirm(_ session: PairingSession, _ attempt: PairingSession.Attempt) -> some View {
        let device = attempt.request.device, computer = device.capabilities.contains(.computer)
        if attempt.keyMatches {
            frame {
                Hero(symbol: device.kind.symbol, color: .accentColor)
                heading(computer ? "Link “\(device.shownName)”?" : "Pair “\(device.shownName)”?",
                        computer ? "Does it show the same code? It will be able to start sessions on this Mac." : "Does it show the same code?")
                Digits(code: attempt.comparison)
            } buttons: {
                Button("Don’t Match") { session.decide(.mismatch) }.controlSize(.large)
                Spacer()
                Escape { remote.endPairing() }
                // Prominent, but never the default: Return mustn't approve a pairing; the digits are read, then clicked.
                Button(computer ? "Link" : "Pair") { session.decide(.pair) }.controlSize(.large).buttonStyle(.borderedProminent)
                    .accessibilityLabel("\(computer ? "Link" : "Pair") \(device.shownName)")
            }
        } else {
            frame {
                Hero(symbol: "exclamationmark.shield.fill", color: .orange)
                heading("Different Security Key", "Something between \(device.shownName) and this Mac changed the connection. Try another network.")
            } buttons: {
                Spacer()
                Button("Close") { session.decide(.mismatch); remote.endPairing() }.keyboardShortcut(.cancelAction).controlSize(.large)
                Button("Start Again") { session.decide(.mismatch); session.restart() }.keyboardShortcut(.defaultAction).controlSize(.large)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    static func symbol(_ reason: PairingSession.Stop) -> String {
        switch reason {
        case .expired: "clock.badge.xmark"
        case .wrongCodes: "lock.trianglebadge.exclamationmark"
        case .twoDevices: "iphone.gen3.badge.exclamationmark"
        case .mismatch: "xmark.shield"
        case .timeout: "hourglass"
        case .cancelled: "xmark.circle"
        case .unsaved: "exclamationmark.triangle"
        }
    }

    static func warns(_ reason: PairingSession.Stop) -> Bool { [.wrongCodes, .twoDevices, .mismatch].contains(reason) }

    static func advice(_ reason: PairingSession.Stop) -> String? {
        switch reason {
        case .twoDevices: "Scan with one device at a time."
        case .mismatch: "Pair only when both show the same code."
        default: nil
        }
    }
}

private struct Escape: View {
    let action: () -> Void

    var body: some View {
        Button("Cancel", action: action)
            .keyboardShortcut(.cancelAction)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
    }
}

private struct Hero: View {
    let symbol: String
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrived = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 60))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(color)
            .symbolEffect(.bounce, value: arrived)
            .frame(height: 72)
            .accessibilityHidden(true)
            .onAppear { if !reduceMotion { arrived = true } }
    }
}

/// The QR on a white card whatever the appearance, so every camera reads it, drawn at a whole number of pixels per
/// module so no edge blurs, with the app's icon in its centre (error correction H keeps it readable under the icon).
private struct QRCard: View {
    let link: String?
    let icon: NSImage?
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let side: CGFloat = 292
    static let most: CGFloat = 252

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(.white)
                .shadow(color: .black.opacity(0.08), radius: 1, y: 0.5)
                .shadow(color: .black.opacity(0.12), radius: 22, y: 8)
                .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous).strokeBorder(.black.opacity(0.07)))
            if let link, let image = Self.image(link, scale: scale) {
                ZStack {
                    Image(decorative: image, scale: scale).interpolation(.none)
                    if let icon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 54, height: 54)
                            .padding(5)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.white))
                    }
                }
                .id(link)
                .transition(.opacity)
            } else {
                Label("Connect this Mac to Wi-Fi or Tailscale", systemImage: "wifi.slash")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.black.opacity(0.5))
                    .padding(24)
            }
        }
        .frame(width: Self.side, height: Self.side)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: link)
        .accessibilityElement()
        .accessibilityLabel("Pairing QR code")
    }

    static func image(_ link: String, scale: CGFloat) -> CGImage? {
        guard let modules = PairingSession.qr(link, scale: 1, correction: "H")?.width, modules > 0 else { return nil }
        let perModule = max(1, (most * scale / CGFloat(modules)).rounded(.down))
        return PairingSession.qr(link, scale: perModule, correction: "H")
    }
}

private struct Digits: View {
    let code: String

    var body: some View {
        let digits = code.filter(\.isNumber).map(String.init)
        HStack(spacing: 16) {
            ForEach([0, 1], id: \.self) { group in
                HStack(spacing: 6) {
                    ForEach(Array(digits.dropFirst(group * 3).prefix(3).enumerated()), id: \.offset) { _, digit in
                        Text(digit)
                            .font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit())
                            .frame(width: 46, height: 62)
                            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.quaternary.opacity(0.7)))
                            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(.separator.opacity(0.6)))
                    }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(digits.joined(separator: " "))
    }
}

/// Closes itself once it has said "Paired"; with VoiceOver on it waits, and has a button to close it.
private struct Done: View {
    let device: DeviceInfo
    let paired: Bool
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private var closesItself: Bool { paired && !voiceOver }
    private var state: String {
        let computer = device.kind == .computer
        return paired ? computer ? "Linked" : "Paired" : computer ? "Linking…" : "Pairing…"
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 22) {
                Image(systemName: paired ? "checkmark.circle.fill" : device.kind.symbol)
                    .font(.system(size: 76))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(paired ? Color.white : Color.accentColor, paired ? Color.green : Color.accentColor.opacity(0.3))
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.pulse, options: .repeating, isActive: !paired && !reduceMotion)
                    .symbolEffect(.bounce, value: reduceMotion ? false : paired)
                    .frame(height: 92)
                    .accessibilityHidden(true)
                VStack(spacing: 6) {
                    Text(device.shownName).font(.title2.weight(.semibold)).lineLimit(2)
                    Text(state).foregroundStyle(.secondary).contentTransition(.opacity)
                }
                .multilineTextAlignment(.center)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: paired)
            Spacer(minLength: 0)
            Spacer(minLength: 0).frame(maxHeight: 20)
            HStack(spacing: 10) {
                Spacer()
                if paired { Escape(action: close) }
                // Unseen rather than gone when nothing needs pressing, so what is above it doesn't move.
                Button(paired ? "Done" : "Cancel", action: close)
                    .keyboardShortcut(paired ? .defaultAction : .cancelAction)
                    .controlSize(.large)
                    .opacity(closesItself ? 0 : 1)
                    .allowsHitTesting(!closesItself)
                    .accessibilityHidden(closesItself)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 28)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: paired, initial: true) {
            if paired, let text = PairingSheet.announcement(.paired(device)) { AccessibilityNotification.Announcement(text).post() }
        }
        .task(id: closesItself) {
            guard closesItself else { return }
            do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
            close()
        }
    }
}

/// Remote's switch, at home in iPhone; Computers shows it too, since linking goes through this Mac's Remote server.
struct RemoteToggle: View {
    @Bindable var store: AccountStore

    var body: some View {
        Toggle(isOn: Binding(get: { store.remote.on }, set: { store.remote.setEnabled($0) })) {
            Text("Side A Remote")
            if !store.remote.available { Text(store.isDemo ? "The demo doesn't serve Remote." : "Move Side A to Applications.") }
        }
        .disabled(!store.remote.available)
    }
}
