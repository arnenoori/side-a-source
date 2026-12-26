import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI
import UserNotifications

@Observable
final class ConnectionTest {
    nonisolated deinit {}

    enum Outcome: Equatable {
        case waiting, running, passed(String), failed(String, detail: String?), notChecked(String?)
    }

    struct Step: Identifiable, Equatable {
        let id: Int
        let title: String
        var outcome: Outcome = .waiting
    }

    static let reaching = 0, relay = 1, paired = 2, notifications = 3

    private(set) var steps: [Step]
    private(set) var running = false
    let mac: PairedMac?
    let name: String
    /// What the computer last said of itself: its version and protocol are in `about`.
    private(set) var hello: Hello?

    init(mac: PairedMac, hello: Hello? = nil) {
        self.mac = mac; self.hello = hello
        name = mac.displayName
        steps = Self.titles(mac.endpoint.kind)
    }

    private init(demo name: String) {
        mac = nil
        self.name = name
        steps = Self.titles()
    }

    static func demo(_ name: String) -> ConnectionTest { ConnectionTest(demo: name) }

    private static func titles(_ kind: HostOS = .macos) -> [Step] {
        ["Reaching \(kind.the())", "Relay", "Paired and live", "Notifications"].enumerated().map { Step(id: $0.offset + 1, title: $0.element) }
    }

    func run(engine: SyncEngine?) async {
        running = true
        defer {
            running = false
            RemoteLog.log(.app, "test connection\n\(report)")
        }
        for index in steps.indices { steps[index].outcome = .running }
        guard let mac else { return await runDemo() }
        let paths = Paths.shared(for: mac.endpoint, credentials: KeychainCredentials())
        async let relay = paths.checkRelay()

        let client = RemoteClient(endpoint: mac.endpoint, credentials: KeychainCredentials())
        var hello: Result<Hello, Error>
        if let known = await engine?.state.hello {
            _ = await paths.retest()
            hello = .success(known)
        } else {
            do { hello = .success(try await client.hello()) } catch { hello = .failure(error) }
        }
        if case .success(let answered) = hello { self.hello = answered }
        let path = await paths.current

        if let path {
            steps[Self.reaching].outcome = .passed(Self.reached(path, mac: name))
        } else {
            let error: Error? = if case .failure(let error) = hello { error } else { nil }
            let tailnet = mac.endpoint.addresses.contains { Tailscale.isTailnet($0.host() ?? "") }
            let vpnUp = await Tailscale.vpnUp()
            let tailscaleOff = tailnet && !vpnUp
            steps[Self.reaching].outcome = Self.unreachable(error, mac: name, tailscaleOff: tailscaleOff, hasRelay: mac.endpoint.relay != nil, kind: mac.endpoint.kind)
        }
        steps[Self.relay].outcome = Self.relayOutcome(await relay, mac: name, kind: mac.endpoint.kind)

        var live = false
        if path == nil {
            steps[Self.paired].outcome = .notChecked("Needs \(mac.endpoint.kind.the()) reached first")
        } else {
            live = await checkPaired(hello, client: client, engine: engine)
        }
        steps[Self.notifications].outcome = await notificationsOutcome(client: live ? client : nil)
    }

    private var stuck: Outcome {
        .failed("Side A on \(name) isn't responding.", detail: "Quit it on \((mac?.endpoint.kind ?? .macos).the(name)) and open it again.")
    }

    private func checkPaired(_ hello: Result<Hello, Error>, client: RemoteClient, engine: SyncEngine?) async -> Bool {
        let outcome: Outcome
        switch hello {
        case .failure(is ServerKeyChanged):
            outcome = .failed("\(name) has a new security key, so this \(ThisDevice.kind) has to pair again.", detail: nil)
        case .failure(let failure as RemoteFailure) where failure.error.code == .busy: outcome = stuck
        case .failure(let failure as RemoteFailure) where failure.retryable:
            outcome = .failed(failure.error.message, detail: nil)
        case .failure(let error as URLError):
            outcome = .failed("Couldn't connect securely to \(name).", detail: "Error \(error.code.rawValue)")
        case .failure(let error):
            outcome = .failed("Something other than Side A answers at this address.", detail: error.localizedDescription)
        case .success(let hello) where !hello.remoteOn:
            outcome = .failed("Remote is off in Side A on \(name).", detail: nil)
        case .success:
            do {
                _ = try await client.sessions()
                // The Mac just answered, so an engine waiting out a backoff tries now.
                outcome = await Self.live(engine)
                    ? .passed("Paired as \(mac?.deviceName ?? "this \(ThisDevice.kind)"), live")
                    : .failed("Connected, but live updates are blocked.", detail: "Update Side A on \(name), then try again.")
            } catch let failure as RemoteFailure where failure.status == 401 {
                outcome = .failed("\(name) doesn't accept this \(ThisDevice.kind) any more.", detail: nil)
            } catch let failure as RemoteFailure where failure.error.code == .busy {
                outcome = stuck
            } catch {
                outcome = .failed(error.localizedDescription, detail: nil)
            }
        }
        steps[Self.paired].outcome = outcome
        if case .passed = outcome { return true }
        return false
    }

    /// iOS has no Settings page for an app that never asked, so one that hasn't is asked here, not pointed at Settings.
    static let notAsked = Outcome.failed("Notifications aren't turned on for Side A Remote.", detail: nil)

    static func notificationsOff(_ status: UNAuthorizationStatus) -> Outcome? {
        switch status {
        case .authorized, .provisional, .ephemeral: nil
        case .notDetermined: notAsked
        default: .failed("Notifications are off for Side A Remote.", detail: "Turn them on in Settings › Notifications.")
        }
    }

    private func notificationsOutcome(client: RemoteClient?) async -> Outcome {
        if let off = Self.notificationsOff(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus) { return off }
        guard mac?.relayURL != nil else { return .notChecked("Allowed here. \(name) needs the relay to send them.") }
        guard let client else { return .notChecked("Allowed here. \(name) couldn't be asked about its last one.") }
        return await Self.pushStatus(client, mac: name)
    }

    private func runDemo() async {
        try? await Task.sleep(for: .milliseconds(600))
        steps[Self.reaching].outcome = .passed(Self.reached(.direct(URL(string: "https://192.168.1.20:47800")!), mac: name))
        steps[Self.relay].outcome = Self.relayOutcome(.answered, mac: name)
        steps[Self.paired].outcome = .passed("Paired as \(ThisDevice.kind), live")
        steps[Self.notifications].outcome = .passed("\(name) can reach this \(ThisDevice.kind)")
    }

    static func reached(_ path: Paths.Path, mac: String) -> String {
        switch path {
        case .relay: "Reached \(mac) through the relay"
        case .direct(let url):
            "Reached \(mac) over \(Tailscale.isTailnet(url.host() ?? "") ? "Tailscale" : "Wi\u{2011}Fi") · \(url.host() ?? "")"
        }
    }

    static func unreachable(_ error: Error?, mac: String, tailscaleOff: Bool, hasRelay: Bool, kind: HostOS = .macos) -> Outcome {
        switch error {
        case is ServerKeyChanged:
            .failed("\(mac) has a new security key, so this \(ThisDevice.kind) has to pair again.", detail: nil)
        case is LocalNetworkDenied:
            .failed("Side A Remote isn't allowed on the local network.", detail: "Turn it on in Settings › Privacy & Security › Local Network.")
        case is RelayRefused:
            .failed(RelayRefused().localizedDescription, detail: nil)
        case let error as URLError where error.isUnanswered:
            .failed("Side A on \(mac) isn't responding.", detail: "Quit it on \(kind.the(mac)) and open it again.")
        default:
            .failed("Couldn't reach \(mac).", detail: tailscaleOff ? "Tailscale looks off on this \(ThisDevice.kind)."
                : hasRelay ? "No address answered, nor did the relay. Is \(kind.the(mac)) awake, with Side A open?"
                : "No address answered. Is \(kind.the(mac)) awake, with Side A open?")
        }
    }

    static func relayOutcome(_ check: Paths.RelayCheck, mac: String, kind: HostOS = .macos) -> Outcome {
        switch check {
        case .notSetUp: .notChecked("Not set up")
        case .answered: .passed("The relay works: \(mac) is online on it")
        case .macOffline: .failed("\(mac) isn't on the relay.", detail: "Open Side A on \(kind.the(mac)) and check that Remote is on.")
        case .refused: .failed(RelayRefused().localizedDescription, detail: nil)
        case .notResponding: .failed("\(mac) is on the relay, but Side A there isn't responding.", detail: "Quit it on \(kind.the(mac)) and open it again.")
        case .failed(let why): .failed("The relay couldn't reach \(mac).", detail: why)
        }
    }

    static func live(_ engine: SyncEngine?, within: Duration = .seconds(6)) async -> Bool {
        guard let engine else { return false }
        if await engine.state.connection.isLive { return true }
        let updates = await engine.observe()
        await engine.reconnectNow()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await state in updates {
                    if Task.isCancelled { return false }
                    if state.connection.isLive { return true }
                }
                return false
            }
            group.addTask {
                do { try await Task.sleep(for: within) } catch { return false }
                return false
            }
            let live = await group.next() ?? false
            group.cancelAll()
            return live
        }
    }

    func sendTestNotification() async {
        running = true
        defer { running = false }
        steps[Self.notifications].outcome = .running
        guard let mac else {
            try? await Task.sleep(for: .milliseconds(400))
            return steps[Self.notifications].outcome = Self.testNotification(.ok, mac: name)
        }
        let client = RemoteClient(endpoint: mac.endpoint, credentials: KeychainCredentials())
        do {
            steps[Self.notifications].outcome = Self.testNotification(try await client.testPush().relay, mac: name)
        } catch {
            steps[Self.notifications].outcome = .failed((error as? RemoteFailure)?.error.message ?? error.localizedDescription, detail: nil)
        }
    }

    static func testNotification(_ relay: DiagnosticPush.Relay, mac: String) -> Outcome {
        switch relay {
        case .ok: .passed("Test notification sent")
        case .unverified: .failed("This \(ThisDevice.kind) hasn't confirmed notifications yet.", detail: "Open Side A Remote again in a moment, then try again.")
        case .gone: .failed("Apple says this \(ThisDevice.kind)'s notification token is gone.", detail: "Open Side A Remote once so it registers again.")
        case .retry, .unreachable: .failed("\(mac) couldn't reach the notification relay.", detail: nil)
        default: .failed("The notification relay refused the test.", detail: nil)
        }
    }

    static func pushStatus(_ client: RemoteClient, mac: String) async -> Outcome {
        guard let push = try? await client.setup().push else { return .notChecked("Allowed here. \(mac) didn't say how its last one went.") }
        guard push.registered else { return .notChecked("Allowed here. This \(ThisDevice.kind) isn't registered with \(mac) yet.") }
        return switch DiagnosticPush.Relay(rawValue: push.lastResult ?? "ok") {
        case .ok: .passed("\(mac) can reach this \(ThisDevice.kind)")
        case .unverified: .notChecked("Allowed here. Waiting for this \(ThisDevice.kind) to confirm notifications.")
        case .gone: .failed("Apple says this \(ThisDevice.kind)'s notification token is gone.", detail: "Open Side A Remote once so it registers again.")
        case .retry, .unreachable: .failed("\(mac) couldn't reach the notification relay.", detail: "It tries again on the next notification.")
        default: .failed("The notification relay refused \(mac)'s last notification.", detail: nil)
        }
    }

    /// Which computer this is, for whoever helps: its own name and version, every address it may be at, and the first 8
    /// characters of its key's hash; never tokens or content.
    var about: String {
        guard let mac else { return "Demo" }
        let endpoint = mac.endpoint
        let own = hello.flatMap { $0.mac.name == name ? nil : "Calls itself \(RequestText.visible($0.mac.name))" }
        let version = hello.map { "Side A \($0.versionLine)" }
        let addresses = endpoint.addresses.compactMap { $0.host() }.joined(separator: ", ")
        return [own, version, addresses, "key \(endpoint.serverKeyHash.prefix(8))…"].compactMap { $0 }.joined(separator: " · ")
    }

    var report: String {
        let info = ClientInfo.current
        let lines = steps.map { step -> String in
            let result: String = switch step.outcome {
            case .passed(let line): "✓ \(line)"
            case .failed(let line, let detail): "✗ \(line)" + (detail.map { " \($0)" } ?? "")
            case .notChecked(let note): "– " + (note ?? "Not checked")
            case .waiting, .running: "– Not checked"
            }
            return "\(step.id). \(step.title): \(result)"
        }
        return (["Side A Remote \(info.version) (\(info.build)) · \(info.system)", "\(mac?.endpoint.kind.titleNoun ?? "Mac") \(name) · \(about)"] + lines)
            .joined(separator: "\n")
    }
}

struct TestConnectionView: View {
    private let link: LiveLink?
    @State private var test: ConnectionTest
    @State private var copies = 0

    init(link: LiveLink) {
        self.link = link
        test = ConnectionTest(mac: link.mac, hello: link.hello)
    }

    init(demo name: String) {
        link = nil
        test = .demo(name)
    }

    var body: some View {
        List {
            Section {
                ForEach(test.steps) { step in
                    StepRow(step: step) {
                        if step.id - 1 == ConnectionTest.notifications, step.outcome == ConnectionTest.notAsked {
                            Button("Turn On Notifications", systemImage: "bell.badge") {
                                Task {
                                    await NotificationsCard.requestAccess()
                                    await test.run(engine: link?.engine)
                                }
                            }
                            .font(.subheadline)
                            .buttonStyle(.borderless)
                            .disabled(test.running)
                        } else if step.id - 1 == ConnectionTest.notifications, step.outcome != .running {
                            Button("Send Test Notification", systemImage: "bell.badge") { Task { await test.sendTestNotification() } }
                                .font(.subheadline)
                                .buttonStyle(.borderless)
                                .disabled(test.running)
                        }
                    }
                }
            } header: {
                Text(test.name)
            }
            Section {
                Button("Run Again", systemImage: "arrow.clockwise") { Task { await test.run(engine: link?.engine) } }
                Button("Copy Report", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = test.report
                    copies += 1
                }
                ShareLink(item: LogExport(), preview: SharePreview("Side A Remote Logs")) {
                    Label("Share Logs", systemImage: "square.and.arrow.up")
                }
            }
            .disabled(test.running)
            Section {} footer: { Text(test.about).textSelection(.enabled) }
        }
        .navigationTitle("Test Connection")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.success, trigger: copies)
        .task { await test.run(engine: link?.engine) }
    }

    private struct StepRow<Action: View>: View {
        let step: ConnectionTest.Step
        @ViewBuilder let action: () -> Action
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                icon.frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    switch step.outcome {
                    case .passed(let line):
                        Text(line)
                    case .failed(let line, let detail):
                        Text(line)
                        if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                    case .notChecked(let note):
                        Text(step.title).foregroundStyle(.secondary)
                        Text(note ?? "Not checked").font(.subheadline).foregroundStyle(.tertiary)
                    case .waiting, .running:
                        Text(step.title).foregroundStyle(.secondary)
                    }
                    action()
                }
            }
            .animation(Motion.smooth(reduceMotion), value: step.outcome)
            .accessibilityElement(children: .contain)
        }

        @ViewBuilder private var icon: some View {
            switch step.outcome {
            case .passed: Image(systemName: "checkmark").foregroundStyle(Color.done).fontWeight(.semibold)
            case .failed: Image(systemName: "xmark").foregroundStyle(Color.destructive).fontWeight(.semibold)
            case .running: ProgressView().controlSize(.small)
            case .waiting, .notChecked: Text("–").foregroundStyle(.tertiary)
            }
        }
    }
}

struct LogExport: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { _ in
            guard let file = RemoteLog.export() else { throw CocoaError(.fileNoSuchFile) }
            return SentTransferredFile(file)
        }
    }
}
