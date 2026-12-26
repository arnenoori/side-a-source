import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

@main
struct SideARemoteApp: App {
    /// This app's page. The id is what the App Store opens by; a name alone finds nothing.
    static let appStore = URL(string: "itms-apps://apps.apple.com/app/id6824351581")!

    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var root: AppRoot
    @State private var lock = AppLock()
    @State private var keys = KeyRequests()
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @AppStorage(Theme.key, store: SharedStorage.defaults) private var theme = Theme.system
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Launch.mark("app init")
        // Before `AppRoot`, whose links pick their first route as they are made.
        Diagnostics.start()
        root = AppRoot(arguments: ProcessInfo.processInfo.arguments)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .measuresWindow()
                .environment(keys)
                .environment(root)
                .environment(root.model)
                #if DEBUG
                .overlay {
                    if let sample = NotificationCardSample(arguments: ProcessInfo.processInfo.arguments) { sample }
                    if let gallery = WidgetGallery(arguments: ProcessInfo.processInfo.arguments) { gallery }
                    if let gallery = ActivityGallery(arguments: ProcessInfo.processInfo.arguments) { gallery }
                    if let gallery = SetupCardGallery(arguments: ProcessInfo.processInfo.arguments) { gallery }
                    if let loopback = CallLoopback(arguments: ProcessInfo.processInfo.arguments) { loopback }
                }
                #endif
                .overlay { PillOverlay() }
                .overlay {
                    if lock.locked { Color(.systemBackground).ignoresSafeArea() }
                }
                .accessibilityHidden(lock.covered)
                .onChange(of: lock.covered, initial: true) { LockWindow.shared.update(lock) }
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                // Switches too: one colour of their own would disagree with every other control.
                .environment(\.accent, accent)
                .tint(accent.color)
                .preferredColorScheme(theme.scheme)
        }
        .commands { RemoteCommands(keys: keys, lock: lock) }
        .onChange(of: scenePhase, initial: true) { _, phase in
            root.setForeground(phase == .active)
            BadgeKeeper.shared.follow(root, inFront: phase == .active)
            lock.phase(phase)
            if phase == .active { DeviceBiometry.shared.refresh() }
        }
    }
}

@Observable
final class AppRoot {
    nonisolated deinit {}

    private(set) var macs: [AppModel] { didSet { attachTips(); publishWidgets() } }
    var shown: String? { didSet { if shown != oldValue, !model.isDemo { ListPrefsStore.setShown(shown) } } }
    var newSession = NewSessionForm()
    private(set) var tips: OnboardingTipState
    private(set) var epoch = 0
    /// A demo opened on the phone, which Leave Demo ends.
    private(set) var reviewing = false
    /// App Review's link, unlike Look Around, also asks for notifications and starts the Live Activity, so the reviewer
    /// can try a request from the Lock Screen.
    private var showsLockScreen = false
    @ObservationIgnored var startLockScreen: () -> Void = {
        Task { @MainActor in
            await ReviewDemo.askForNotifications()
            ReviewDemo.startActivity()
        }
    }
    private let unpaired = AppModel.unpaired()
    /// True when the Keychain was locked at launch so paired computers could not be read yet.
    private(set) var pairingsUnavailable = false
    @ObservationIgnored private let loadPairings: () -> PairedMac.LoadResult
    /// The phone's one call, which a Mac leaving the app ends. Tests give their own.
    @ObservationIgnored var calls = Calls.shared
    /// Persistence cleanup invoked when forgetting a real (non-demo) Mac. Injectable for tests.
    @ObservationIgnored var forgetStored: @MainActor (String) -> Void = { AppRoot.forgetStored(macID: $0) }

    var model: AppModel { macs.first ?? unpaired }

    var current: AppModel { shown.flatMap(model(for:)) ?? model }

    var visible: [AppModel] { shown.flatMap(model(for:)).map { [$0] } ?? macs }

    var canStartSession: Bool { visible.contains { $0.tools.can(.hosted) } }

    func action(for url: URL) -> LinkAction { LinkAction.of(url, pairedMacs: macs.filter { !$0.isDemo }.count) }

    func model(for macID: String) -> AppModel? { macs.first { $0.macID == macID } }

    var waiting: [RemoteRequest] {
        macs.count == 1 ? model.requests.open : macs.flatMap(\.requests.open).sorted { $0.arrivedAt < $1.arrivedAt }
    }

    func model(answering request: RequestID) -> AppModel? {
        macs.first { $0.requests.request(request) != nil }
    }

    func model(owning session: SessionKey) -> AppModel? {
        macs.first { $0.sessions.session(session) != nil } ?? macs.first { $0.transcripts.messages[session] != nil }
    }

    init(arguments: [String] = [], loadPairings: @escaping () -> PairedMac.LoadResult = { PairedMac.allResult() }) {
        self.loadPairings = loadPairings
        #if DEBUG
        let demo = arguments.contains("--demo")
        #else
        let demo = false
        #endif
        tips = OnboardingTipState(persist: !demo)
        if demo {
            macs = [.demo()]
            #if DEBUG
            if let index = arguments.firstIndex(of: "--demo-macs"), index + 1 < arguments.count, ["2", "3"].contains(arguments[index + 1]) {
                macs.append(.demoSecond())
                if arguments[index + 1] == "3" { macs.append(.demoThird()) }
                DemoMoves.link(self)
                DemoStandby.link(self)
            }
            if arguments.contains("--demo-solo") { DemoSolo.apply(to: macs[0]) }
            if arguments.contains("--demo-codex-asks") { DemoCodexAsks.apply(to: macs[0]) }
            if arguments.contains("--demo-stream") { DemoStream.start(model) }
            if arguments.contains("--demo-long-turn") { DemoTranscriptOpen.longTurn(model, arguments: arguments) }
            if arguments.contains("--demo-context") { DemoTranscriptOpen.context(model) }
            if arguments.contains("--demo-pasted") { DemoTranscriptOpen.pasted(model) }
            if arguments.contains("--demo-turn") { DemoTurn.start(model) }
            // A photo takes this long to go up, to watch a slow upload.
            if let index = arguments.firstIndex(of: "--demo-upload-ms"), index + 1 < arguments.count, let ms = Int(arguments[index + 1]) {
                macs[0].tools.attachments.uploader = { _ in
                    try await Task.sleep(for: .milliseconds(ms))
                    return "demo-\(UUID().uuidString)"
                }
            }
            if arguments.contains("--demo-activity") { DemoActivity.start() }
            if arguments.contains("--demo-activity-stale") { DemoActivity.stale() }
            if let index = arguments.firstIndex(of: "--demo-activity-focus") { DemoActivity.focus(doneAfter: arguments.dropFirst(index + 1).first.flatMap(Double.init)) }
            if let index = arguments.firstIndex(of: "--attention"), index + 1 < arguments.count {
                let kind = HostedAttention.Kind(rawValue: arguments[index + 1])
                let text = switch kind {
                case .trust: "Do you trust the files in this folder?"
                case .unsent: "It may not have been sent."
                default: "It may not have compacted. Check the terminal."
                }
                macs[0].tools.show(HostedAttention(name: "sa-side-a-91be", kind: kind, text: text))
            }
            if let index = arguments.firstIndex(of: "--pill"), index + 1 < arguments.count {
                let text = arguments[index + 1]
                Launch.afterFirstFrame { Pill.show(text) {} }
            }
            if arguments.contains("--clipboard-image") {
                UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { context in
                    UIColor.systemOrange.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
                }
            }
            DemoMacPanel.apply(to: self)
            DemoAnswers.apply(to: macs[0], arguments: arguments)
            DemoNoSessions.apply(to: macs[0], arguments: arguments)
            #endif
        } else {
            switch loadPairings() {
            case .loaded(let list):
                macs = list.map(AppModel.live)
                shown = Self.storedShown(in: macs)
                pairingsUnavailable = false
            case .unavailable:
                macs = []
                pairingsUnavailable = true
            }
        }
        attachTips()
        WidgetPublisher.shared.sources = { [weak self] in self?.macs ?? [] }
        Launch.afterFirstFrame { [weak self] in self?.publishWidgets() }
        Launch.mark("models ready", "\(macs.count) Mac\(macs.count == 1 ? "" : "s")")
    }

    private static func storedShown(in macs: [AppModel]) -> String? {
        ListPrefsStore.shown().flatMap { id in macs.contains { $0.macID == id } ? id : nil }
    }

    private func attachTips() {
        for mac in macs where mac.tips !== tips { mac.tips = tips }
    }

    func setWorkingDelivery(_ value: WorkingDeliveryDefault) {
        tips.setWorkingDelivery(value)
        for mac in macs { mac.deliveryChoices.clearAll() }
    }

    private func publishWidgets() {
        guard !pairingsUnavailable else { return }
        if model.isDemo || !macs.isEmpty {
            WidgetPublisher.shared.refresh()
        } else {
            WidgetPublisher.shared.clear()
        }
    }

    func setForeground(_ foreground: Bool) {
        if showsLockScreen { if foreground { ReviewDemo.cancelRequest() } else { ReviewDemo.scheduleRequest() } }
        if foreground { relinkMacs() }
        if foreground { takeNotificationDrafts() }
        for mac in macs { mac.link?.setForeground(foreground) }
        if foreground { Launch.afterFirstFrame { Task { await Revocations.run() } } }
    }

    func takeNotificationDrafts() {
        for mac in macs where !mac.isDemo {
            for (session, text) in NotificationDrafts.take(mac: mac.macID) {
                mac.transcripts.drafts[session] = NotificationDrafts.joined(mac.transcripts.drafts[session], text)
            }
        }
    }

    /// A launch before first unlock can miss either the Keychain pairings list or the App Group outbox; when the app
    /// comes forward, retry loading both so paired computers never stay hidden or stuck connecting for the process lifetime.
    private func relinkMacs() {
        if pairingsUnavailable && !model.isDemo {
            if case .loaded(let list) = loadPairings() {
                pairingsUnavailable = false
                if !list.isEmpty {
                    macs = list.map(AppModel.live)
                    shown = Self.storedShown(in: macs)
                    epoch += 1
                    return
                }
            }
        }
        for index in macs.indices where macs[index].link == nil && !macs[index].isDemo {
            guard let pairing = macs[index].pairing else { continue }
            macs[index] = .live(pairing)
        }
    }

    func paired(_ mac: PairedMac) {
        let wasUnavailable = pairingsUnavailable
        pairingsUnavailable = false
        let id = mac.endpoint.macID
        for stale in macs where stale.macID != id && stale.tools.answersAs == id { MacTags.carry(from: stale.macID, to: id) }
        let leftDemo = model.isDemo
        if leftDemo {
            if reviewing { ReviewDemo.end() }
            reviewing = false
            for mac in macs { calls.macGone(mac.macID) }
            showsLockScreen = false
            tips = OnboardingTipState(persist: true)
            macs = []
            epoch += 1
        }
        if wasUnavailable || leftDemo, case .loaded(let existing) = loadPairings() {
            let others = existing.filter { $0.endpoint.macID != id }
            if !others.isEmpty {
                macs = others.map(AppModel.live)
            }
        }
        if let index = macs.firstIndex(where: { $0.macID == id }) {
            // Its model goes, and nothing could show or end a call on it. Its cache stays, drafts and cached transcripts
            // with it, for the new model to read back: none of it came from the pairing being replaced.
            calls.macGone(id)
            macs[index].link?.stop()
            Paths.forget(macID: id)
            macs[index] = .live(mac)
        } else {
            if macs.isEmpty { epoch += 1 }
            macs.append(.live(mac))
            // A list still filtered to another computer would hide the one just paired.
            shown = nil
        }
        if wasUnavailable || leftDemo {
            for existing in macs { existing.link?.setForeground(true) }
        } else {
            macs.first { $0.macID == id }?.link?.setForeground(true)
        }
        for stale in macs where stale.macID != id && stale.tools.answersAs == id { forget(stale.macID) }
    }

    /// Look Around asks for nothing: a prompt answered here would leave the real one after pairing unable to ask.
    func openDemo(review: Bool = false) {
        for mac in macs {
            calls.macGone(mac.macID)
            mac.link?.stop()
        }
        tips = OnboardingTipState(persist: false)
        macs = [.demo()]
        shown = nil
        reviewing = true
        showsLockScreen = review
        epoch += 1
        if review { startLockScreen() }
    }

    func leaveDemo() {
        ReviewDemo.end()
        reviewing = false
        for mac in macs { calls.macGone(mac.macID) }
        showsLockScreen = false
        tips = OnboardingTipState(persist: true)
        switch loadPairings() {
        case .loaded(let list):
            pairingsUnavailable = false
            macs = list.map(AppModel.live)
            shown = Self.storedShown(in: macs)
        case .unavailable:
            pairingsUnavailable = true
            macs = []
        }
        epoch += 1
        for mac in macs { mac.link?.setForeground(true) }
    }

    /// A Mac's page › Unpair This Mac: only that Mac goes. Its record goes first, so a relaunch doesn't
    /// bring it back; its token stays until the Mac has heard `DELETE /v1/devices/self` (`Revocations`).
    func forget(_ macID: String) {
        guard let index = macs.firstIndex(where: { $0.macID == macID }) else { return }
        let gone = macs.remove(at: index)
        calls.macGone(macID)
        if shown == macID { shown = nil }
        if newSession.macID == macID { newSession.macID = nil }
        if macs.isEmpty { epoch += 1 }
        if !gone.isDemo { forgetStored(macID) }
        guard let link = gone.link else { return }
        link.flights.forgetFlights()
        link.mac.forget()
        PushRegistrar.shared.endActivitiesIfOff()
        link.stop()
        Task {
            Paths.forget(macID: macID)
            await Revocations.run()
        }
    }

    private static func forgetStored(macID: String) {
        StateCache.remove(macID)
        NotificationPrefs.forget(macID: macID)
        PushRegistrar.shared.forgetQuietOwed(macID: macID)
        ListPrefsStore.forget(mac: macID)
        SettledDropsStore.forget(mac: macID)
        MacNicknames.set(nil, for: macID)
        MacTags.forget(mac: macID)
        MacShapes.forget(mac: macID)
    }
}
