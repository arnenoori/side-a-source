import AppKit
import Combine
import Foundation
import os
import SideACore
import SideASessionKit
import Sparkle
import SwiftUI

/// Compatibility namespace bridging `QuietInstallCore` and `UserPresence`.
enum QuietInstall {
    static let away: TimeInterval = UpdatePolicy.quietIdleSeconds
    static let interval: TimeInterval = 60

    typealias Activity = QuietInstallCore.Activity
    typealias Hold = QuietInstallCore.Hold

    static func hold(automatic: Bool, staged: Bool, presence: UserPresence, activity: Activity) -> Hold? {
        QuietInstallCore.hold(
            automatic: automatic,
            staged: staged,
            presence: QuietPresence(idleSeconds: presence.idle, screenLocked: presence.locked),
            activity: activity
        )
    }
}

/// Wall-clock + backoff helper for scheduled feed checks.
enum UpdateSchedule {
    static let interval: TimeInterval = UpdatePolicy.feedCheckInterval
    static let retry: TimeInterval = 10 * 60
    static let tick: TimeInterval = UpdatePolicy.scheduleTickInterval

    static func due(lastCheck: Date?, offline: Bool, now: Date) -> Bool {
        guard let lastCheck else { return true }
        let age = now.timeIntervalSince(lastCheck)
        // A clock set back would otherwise hold checks off until it caught up.
        return age < 0 || age >= (offline ? retry : interval)
    }
}

/// The version this Mac last ran, so the menu can say "Updated to X" for a day afterwards.
struct UpdateHistory {
    static let shown: TimeInterval = 24 * 3600
    private static let lastKey = "SideALastLaunchedVersion", toKey = "SideAUpdatedTo", atKey = "SideAUpdatedAt"
    let defaults: UserDefaults

    /// Records a launch of `version`; newer than the last one launched counts as an update.
    func launched(_ version: String, now: Date = Date()) {
        let last = defaults.string(forKey: Self.lastKey)
        defaults.set(version, forKey: Self.lastKey)
        guard let last, last != version else { return }
        if version.compare(last, options: .numeric) == .orderedDescending {
            defaults.set(version, forKey: Self.toKey)
            defaults.set(now.timeIntervalSince1970, forKey: Self.atKey)
        } else {
            defaults.removeObject(forKey: Self.toKey)
        }
    }

    /// The version this Mac updated to within the last day, while it is still the one running.
    func recent(_ current: String, now: Date = Date()) -> String? {
        guard let version = defaults.string(forKey: Self.toKey), version == current,
              let at = defaults.object(forKey: Self.atKey) as? Double else { return nil }
        let age = now.timeIntervalSince1970 - at
        return age >= 0 && age < Self.shown ? version : nil
    }

    static func notes(_ version: String) -> URL {
        // swiftlint:disable:next force_unwrapping -- changelog anchor URL on fixed host
        URL(string: "https://getsidea.com/changelog/#v\(version)")!
    }
}

/// Thread-safe routing snapshot for Sparkle's `feedURLString(for:)` and `willDownloadUpdate(_:with:)` callbacks.
final class LoopbackRouteBox: @unchecked Sendable {
    struct Route: Sendable {
        let targetBuild: String
        let feedURL: URL
        let expectedRemoteURL: URL
        let localArtifactURL: URL
    }

    private let lock = NSLock()
    private let defaultFeedURL: URL?
    private var active: Route?

    init(defaultFeedURL: URL?) {
        self.defaultFeedURL = defaultFeedURL
    }

    func set(_ route: Route?) {
        lock.withLock { active = route }
    }

    func feedURLString() -> String? {
        lock.withLock { active?.feedURL.absoluteString ?? defaultFeedURL?.absoluteString }
    }

    func targetBuild() -> String? {
        lock.withLock { active?.targetBuild }
    }

    func hasActiveRoute() -> Bool {
        lock.withLock { active != nil }
    }

    /// Returns the token-scoped loopback artifact URL ONLY when Sparkle's exact request URL matches the staged payload.
    func redirect(requestURL: URL?) -> URL? {
        lock.withLock {
            guard let active, requestURL == active.expectedRemoteURL else { return nil }
            return active.localArtifactURL
        }
    }
}

/// Non-stalling Sparkle 2 user driver used ONLY for on-demand apply transactions from the loopback cache.
/// Never replies `.skip` (structurally eliminating `SUSkippedVersion` poisoning).
@MainActor
final class UpdateUserDriver: NSObject, SPUUserDriver {
    var shouldInstallSilently: (String?) -> Bool = { _ in false }
    var onError: ((Error) -> Void)?
    var onUpToDate: (() -> Void)?

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        reply(shouldInstallSilently(appcastItem.versionString) ? .install : .dismiss)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        onUpToDate?()
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        onError?(error)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        reply(shouldInstallSilently(nil) ? .install : .dismiss)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() {}
    func dismissUpdateInstallation() {}
}

/// Single-source-of-truth macOS updater coordinator driven by `UpdaterFSM`.
@MainActor
final class Updates: NSObject, ObservableObject, SPUUpdaterDelegate {
    private static let autoUpdateKey = "SideAAutomaticallyUpdates"
    private static let legacyAutoKey = "SUAutomaticallyUpdate"
    private static let skippedVersionKey = "SUSkippedVersion"

    private let logger = Logger(subsystem: "com.arnenoori.sidea", category: "updates")

    @Published private(set) var canCheck = false
    @Published private(set) var available: String?
    @Published private(set) var phase: UpdaterFSM.Phase = .idle
    @Published private(set) var rolledBack: (kept: String, skipped: String)?
    @Published private(set) var needsRelocation = false
    @Published private(set) var needsWritableFolder = false
    @Published var automaticallyUpdates = true {
        didSet {
            guard automaticallyUpdates != oldValue else { return }
            defaults.set(automaticallyUpdates, forKey: Self.autoUpdateKey)
            if enabled { refreshQuietWatcher() }
        }
    }

    var presence: () -> UserPresence = { UserPresence.now() }
    var activity: () -> QuietInstall.Activity = { QuietInstall.Activity() }
    /// Called inside the committed handoff barrier immediately before relaunch.
    var willRelaunch: (() -> Void)?
    /// Called if an apply or relocation transaction aborts or fails before Side A terminates.
    var cancelRelaunchHandoff: (() -> Void)?
    /// Stops accepting new pool connections and waits boundedly for active streams to finish.
    var drainPool: (TimeInterval) async -> Bool = { _ in true }
    /// Resumes accepting pool connections when a silent apply aborts cleanly.
    var cancelPoolDrain: () -> Void = {}
    /// How long Sparkle gets to terminate and relaunch Side A after apply dispatch. Tests shorten it.
    var relaunchGrace: Duration = .seconds(90)
    /// Exposed for diagnostics; nil during normal self-healing operation.
    var failure: Int? { lastErrorCode }
    var canUpdate: Bool { enabled && (canCheck || fsm.readyArtifact != nil || needsRelocation) }
    var hold: QuietInstall.Hold? {
        QuietInstall.hold(
            automatic: automaticallyUpdates,
            staged: fsm.readyArtifact != nil,
            presence: presence(),
            activity: activity()
        )
    }

    private(set) var fsm: UpdaterFSM
    private let defaults: UserDefaults
    private let history: UpdateHistory
    private let version: String?
    private let build: String
    private let feedURL: URL?
    private let publicKeyBase64: String?
    private let updatesRoot: URL
    private let healthStore: UpdateHealthStore
    private let stager: ArtifactStager
    private let promptPanel = UpdatePromptPanel()
    private let driver = UpdateUserDriver()
    private let routeBox: LoopbackRouteBox
    private let observers = NotificationBag()

    private var enabled = false
    private var cachedLocationStatus: AppCopies.BundleLocationStatus
    private var updater: SPUUpdater?
    private var loopback: LoopbackCacheServer?
    private var activeApplyGeneration: UInt64?
    private var activeApplyBuild: String?
    private var terminationObserved = false
    private var cachedQuitInstall: (artifact: CachedUpdateArtifact, fileURL: URL, format: String)?
    private var lastErrorCode: Int?
    private var scheduleTicker: Timer?
    private var quietTicker: Timer?
    private var downloadTask: Task<Void, Never>?
    private var relaunchWait: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private let clockStart = ContinuousClock.now
    private var nowOffset: Double = 0

    // swiftlint:disable:next user_defaults_standard -- Updates owns its preference keys; tests inject isolated suites
    init(
        defaults: UserDefaults = .standard,
        history: UpdateHistory? = nil,
        version: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        build: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
        root: URL? = nil,
        stager: ArtifactStager? = nil,
        appWritable: Bool? = nil
    ) {
        self.defaults = defaults
        self.history = history ?? UpdateHistory(defaults: defaults)
        self.version = version
        let resolvedBuild = build ?? "0"
        self.build = resolvedBuild
        let resolvedFeedURL = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String).flatMap(URL.init(string:))
        self.feedURL = resolvedFeedURL
        self.publicKeyBase64 = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        self.routeBox = LoopbackRouteBox(defaultFeedURL: resolvedFeedURL)

        let resolvedRoot = root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SideA/updates", isDirectory: true)
        self.updatesRoot = resolvedRoot
        self.healthStore = UpdateHealthStore(root: resolvedRoot)
        self.stager = stager ?? ArtifactStager(root: resolvedRoot)

        let isEnabled = !ProcessInfo.processInfo.arguments.contains("--demo")
            && Bundle.main.bundleURL.pathExtension == "app"
            && resolvedFeedURL != nil
            && publicKeyBase64 != nil

        let initialLocation = AppCopies.locationStatus(defaults: defaults)
        self.cachedLocationStatus = initialLocation
        let writable = appWritable ?? {
            switch initialLocation {
            case .writable, .needsAdminAuthorization: return true
            case .needsRelocation, .unwritableEverywhere: return false
            }
        }()

        // Keep `--demo` and unbundled development launches completely isolated from production update state.
        let touchesStore = isEnabled || root != nil
        let blacklist = touchesStore ? healthStore.loadBlacklist() : []
        let startup: UpdateHealthStore.StartupCheckResult = touchesStore
            ? healthStore.recordStartup(installedBuild: resolvedBuild)
            : .clean
        let pendingSentinel: UpdateHealthSentinel?
        let rollbackRequired: Bool
        switch startup {
        case .monitoring(let sentinel):
            pendingSentinel = sentinel
            rollbackRequired = false
        case .rollbackRequired(let sentinel):
            pendingSentinel = sentinel
            rollbackRequired = true
        case .clean:
            pendingSentinel = nil
            rollbackRequired = false
        }

        self.fsm = UpdaterFSM(
            installedBuild: resolvedBuild,
            installedVersion: version ?? resolvedBuild,
            appWritable: writable,
            pendingSentinel: pendingSentinel,
            rollbackRequired: rollbackRequired,
            blacklistedBuilds: blacklist
        )
        super.init()

        // swiftlint:disable:next user_defaults_standard -- detect isolated test suites vs production standard defaults
        let touchesDefaults = isEnabled || defaults !== UserDefaults.standard
        if touchesDefaults {
            // Migrate user's legacy SUAutomaticallyUpdate preference and persist the resolved default BEFORE
            // configureSparkle() sets automaticallyDownloadsUpdates = false (which Sparkle persists to SUAutomaticallyUpdate).
            if defaults.object(forKey: Self.autoUpdateKey) != nil {
                self.automaticallyUpdates = defaults.bool(forKey: Self.autoUpdateKey)
            } else if defaults.object(forKey: Self.legacyAutoKey) != nil {
                self.automaticallyUpdates = defaults.bool(forKey: Self.legacyAutoKey)
                defaults.set(self.automaticallyUpdates, forKey: Self.autoUpdateKey)
            } else {
                self.automaticallyUpdates = true
                defaults.set(true, forKey: Self.autoUpdateKey)
            }
            defaults.removeObject(forKey: Self.skippedVersionKey)
        } else if defaults.object(forKey: Self.autoUpdateKey) != nil {
            self.automaticallyUpdates = defaults.bool(forKey: Self.autoUpdateKey)
        }

        if let idx = ProcessInfo.processInfo.arguments.firstIndex(of: "--rollback-from"),
           idx + 1 < ProcessInfo.processInfo.arguments.count {
            let skipped = ProcessInfo.processInfo.arguments[idx + 1]
            self.rolledBack = (kept: version ?? resolvedBuild, skipped: skipped)
        }

        enabled = isEnabled
        syncPublishedState()

        if enabled {
            if let version { self.history.launched(version) }
            configureSparkle()
            canCheck = true
            observeTerminationAndPresence()
            switch startup {
            case .rollbackRequired(let sentinel):
                executeRollbackNow(sentinel: sentinel)
            case .monitoring:
                armStartupHealthWatchdog()
            case .clean:
                evaluateBundleLocationOnLaunch()
                scheduleChecks()
            }
        }
    }

    func updated(now: Date = Date()) -> String? {
        version.flatMap { history.recent($0, now: now) }
    }

    /// Interactive "Check for Updates…" action: never shows a blocking NSAlert modal.
    func check() {
        refreshLocationStatus()
        if needsRelocation {
            presentRelocationPrompt()
            return
        }
        if needsWritableFolder {
            chooseWritableFolderAndRelocate()
            return
        }
        dispatch(.checkRequested(userInitiated: true))
    }

    /// Background check triggered by schedule, wake, or Side A Remote `POST /v1/update/check`.
    func checkQuietly() -> Bool {
        guard enabled else { return false }
        if fsm.readyArtifact != nil {
            Task { [weak self] in await self?.pollForSupersession() }
            return true
        }
        guard canCheck else { return false }
        dispatch(.checkRequested(userInitiated: false))
        return true
    }

    /// Triggers immediate "Quit & Refresh" if a verified update is staged, or initiates a check otherwise.
    func install() {
        if fsm.readyArtifact != nil {
            dispatch(.userClickedQuitAndRefresh)
            return
        }
        check()
    }

    func installIfQuiet() {
        let quiescent = hold == nil
        dispatch(.quietTick(
            quiescent: quiescent,
            automaticallyUpdates: automaticallyUpdates,
            needsAdminAuthorization: needsAdminAuthorization
        ))
    }

    func checkIfDue() {
        let now = monotonicNow()
        guard fsm.isCheckDue(now: now) else { return }
        if fsm.readyArtifact != nil {
            Task { [weak self] in await self?.pollForSupersession() }
            return
        }
        _ = checkQuietly()
    }

    /// Opens an NSOpenPanel if both `/Applications` and `~/Applications` are unwritable (e.g., strict MDM).
    func chooseWritableFolderAndRelocate() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Move Side A Here"
        panel.message = "Choose a writable folder where Side A can keep itself up to date."
        panel.begin { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            Task { @MainActor [weak self] in
                await self?.performRelocation(customFolder: folder)
            }
        }
    }

    // MARK: - FSM Event Dispatch & Effect Runner

    func dispatch(_ event: UpdaterFSM.Event) {
        let effects = fsm.handle(event, now: monotonicNow())
        syncPublishedState()
        refreshQuietWatcher()
        for effect in effects {
            run(effect)
        }
    }

    private var needsAdminAuthorization: Bool {
        if case .needsAdminAuthorization = cachedLocationStatus { return true }
        return false
    }

    private func refreshLocationStatus() {
        cachedLocationStatus = AppCopies.locationStatus(defaults: defaults)
        syncPublishedState()
    }

    private func syncPublishedState() {
        phase = fsm.phase
        available = fsm.readyArtifact?.version
        switch cachedLocationStatus {
        case .needsRelocation:
            needsRelocation = enabled
            needsWritableFolder = false
        case .unwritableEverywhere:
            needsRelocation = false
            needsWritableFolder = enabled
        case .writable, .needsAdminAuthorization:
            needsRelocation = false
            needsWritableFolder = false
        }
    }

    private func run(_ effect: UpdaterFSM.Effect) {
        switch effect {
        case .presentRelocationPrompt:
            presentRelocationPrompt()

        case .fetchSignedFeed(let gen, let userInitiated):
            Task { [weak self] in
                await self?.performFeedFetch(generation: gen, userInitiated: userInitiated)
            }

        case .downloadPayload(let gen, let item, let payload):
            downloadTask?.cancel()
            downloadTask = Task { [weak self] in
                await self?.performDownload(generation: gen, item: item, payload: payload)
            }

        case .cancelActiveDownload:
            downloadTask?.cancel()
            downloadTask = nil

        case .evictStagedArtifact(let oldBuild):
            if cachedQuitInstall?.artifact.build == oldBuild { cachedQuitInstall = nil }
            Task { [stager] in await stager.evict(build: oldBuild) }

        case .presentQuitAndRefreshHUD(let artifact):
            presentQuitRefreshHUD(artifact: artifact, refreshing: false)

        case .dismissQuitAndRefreshHUD:
            promptPanel.dismiss()

        case .beginHandoffBarrier(let gen, let artifact, let trigger):
            if trigger == .appQuit { return }
            if trigger == .userPrompt {
                presentQuitRefreshHUD(artifact: artifact, refreshing: true)
            }
            Task { [weak self] in
                await self?.performHandoffBarrier(generation: gen, artifact: artifact, trigger: trigger)
            }

        case .revertHandoffBarrier:
            cancelPoolDrain()
            cancelRelaunchHandoff?()
            AppCopies.clearRelaunchMarker()

        case .executeSparkleApply(let gen, let artifact, let trigger):
            Task { [weak self] in
                await self?.performSparkleApply(generation: gen, artifact: artifact, trigger: trigger)
            }

        case .resetSparkleCacheAndRecreateUpdater:
            resetSparkleState()

        case .executeRecoveryApply(let gen, let artifact, let trigger):
            if trigger == .appQuit { return }
            Task { [weak self] in
                await self?.performRecoveryApply(generation: gen, artifact: artifact, trigger: trigger)
            }

        case .persistHealthSentinel(let sentinel):
            // swiftlint:disable:next swallowed_try -- best-effort health sentinel write before swap
            try? healthStore.saveSentinel(sentinel)

        case .clearHealthSentinel:
            healthStore.clearSentinel()

        case .recordBlacklistedBuild(let badBuild):
            healthStore.addBlacklisted(build: badBuild)

        case .executeAtomicRollback(let sentinel):
            executeRollbackNow(sentinel: sentinel)

        case .showUpToDateFeedback:
            promptPanel.show(
                mode: .upToDate(version: version ?? build),
                callbacks: UpdatePromptPanel.Callbacks(
                    onPrimary: { [weak self] in self?.promptPanel.dismiss() },
                    onSecondary: { [weak self] in self?.promptPanel.dismiss() },
                    onReleaseNotes: {}
                )
            )
        }
    }

    // MARK: - Feed, Staging, Supersession

    private func hostEnvironment() -> UpdateHostEnvironment {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        #if arch(arm64)
        let isARM64 = true
        #else
        let isARM64 = false
        #endif
        let sparkleBinary = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle")
        let sparkleSize = (try? FileManager.default.attributesOfItem(atPath: sparkleBinary.path)[.size] as? NSNumber)?.uint64Value
        return UpdateHostEnvironment(
            installedBuild: build,
            osVersion: osVersion,
            isARM64: isARM64,
            allowedChannels: [],
            sparkleExecutableSize: sparkleSize
        )
    }

    private func performFeedFetch(generation: UInt64, userInitiated: Bool) async {
        guard let feedURL, let publicKeyBase64 else {
            dispatch(.feedNetworkFailed(generation: generation))
            return
        }
        let result = await stager.fetchSignedFeed(url: feedURL, publicKeyBase64: publicKeyBase64, forceFresh: userInitiated)
        switch result {
        case .notModified:
            if let cached = await stager.cachedSignedAppcast(),
               let item = cached.bestEligibleUpdate(for: hostEnvironment(), blacklistedBuilds: fsm.blacklistedBuilds),
               let payload = item.bestPayload(for: hostEnvironment()) {
                let hit = await stager.lookupCached(item: item, payload: payload, publicKeyBase64: publicKeyBase64)
                await rememberQuitInstallIfFull(hit)
                dispatch(.feedFound(generation: generation, item: item, payload: payload, cachedArtifact: hit))
            } else {
                dispatch(.feedNotModified(generation: generation))
            }
        case .verified(let appcast, _):
            let host = hostEnvironment()
            guard let item = appcast.bestEligibleUpdate(for: host, blacklistedBuilds: fsm.blacklistedBuilds),
                  let payload = item.bestPayload(for: host) else {
                dispatch(.feedUpToDate(generation: generation))
                return
            }
            let hit = await stager.lookupCached(item: item, payload: payload, publicKeyBase64: publicKeyBase64)
            await rememberQuitInstallIfFull(hit)
            dispatch(.feedFound(generation: generation, item: item, payload: payload, cachedArtifact: hit))
        case .invalidSignature:
            dispatch(.feedSignatureInvalid(generation: generation))
        case .networkError:
            dispatch(.feedNetworkFailed(generation: generation))
        }
    }

    private func pollForSupersession() async {
        guard let feedURL, let publicKeyBase64, let staged = fsm.readyArtifact else { return }
        let result = await stager.fetchSignedFeed(url: feedURL, publicKeyBase64: publicKeyBase64, forceFresh: false)
        switch result {
        case .notModified:
            fsm.recordFeedCheck(now: monotonicNow())
            return
        case .verified(let appcast, _):
            fsm.recordFeedCheck(now: monotonicNow())
            let host = hostEnvironment()
            guard let newer = appcast.supersedes(stagedBuild: staged.build, for: host, blacklistedBuilds: fsm.blacklistedBuilds),
                  let payload = newer.bestPayload(for: host) else {
                return
            }
            logger.info("Evicting superseded staged build \(staged.build, privacy: .public) in favor of \(newer.build, privacy: .public).")
            dispatch(.feedSuperseded(item: newer, payload: payload))
        case .invalidSignature, .networkError:
            return
        }
    }

    private func performDownload(generation: UInt64, item: SignedAppcastItem, payload: UpdatePayload) async {
        guard let publicKeyBase64 else {
            dispatch(.downloadFailed(generation: generation, fallbackFullPayload: nil))
            return
        }
        do {
            let artifact = try await stager.downloadAndVerify(item: item, payload: payload, publicKeyBase64: publicKeyBase64)
            guard !Task.isCancelled else { return }
            await rememberQuitInstallIfFull(artifact)
            dispatch(.downloadCompleted(generation: generation, artifact: artifact))
        } catch {
            guard !Task.isCancelled else { return }
            logger.error("Update payload download failed: \(error.localizedDescription, privacy: .public)")
            let fallback: UpdatePayload? = payload.kind == .delta ? item.enclosure : nil
            dispatch(.downloadFailed(generation: generation, fallbackFullPayload: fallback))
        }
    }

    private func rememberQuitInstallIfFull(_ artifact: CachedUpdateArtifact?) async {
        guard let artifact,
              artifact.payload.kind == .full,
              let format = ArtifactStager.archiveFormat(for: artifact.payload.url) else {
            return
        }
        let fileURL = await stager.cachedFileURL(sha256: artifact.sha256)
        cachedQuitInstall = (artifact: artifact, fileURL: fileURL, format: format)
    }

    // MARK: - Atomic Handoff Barrier, Loopback Sparkle Apply, Isolated Recovery

    private func performHandoffBarrier(generation: UInt64, artifact: CachedUpdateArtifact, trigger: UpdaterFSM.ApplyTrigger) async {
        let drained = await drainPool(UpdatePolicy.poolDrainTimeoutSeconds)
        if !drained && trigger == .silent {
            dispatch(.handoffDrainTimedOut(generation: generation))
            return
        }

        if Bundle.main.bundleURL.pathExtension == "app" {
            do {
                try healthStore.snapshotLKG(from: Bundle.main.bundleURL)
            } catch {
                logger.error("Couldn't snapshot LKG bundle before update: \(error.localizedDescription, privacy: .public)")
            }
        }

        AppCopies.markRelaunching(targetBuild: artifact.build, isRollback: false)
        willRelaunch?()
        dispatch(.handoffReady(generation: generation, needsAdminAuthorization: needsAdminAuthorization))
    }

    private func performSparkleApply(generation: UInt64, artifact: CachedUpdateArtifact, trigger: UpdaterFSM.ApplyTrigger) async {
        guard let updater,
              let appcastData = await stager.cachedSignedAppcast()?.rawSignedData else {
            dispatch(.sparkleApplyFailed(generation: generation, needsAdminAuthorization: needsAdminAuthorization))
            return
        }

        let fileURL = await stager.cachedFileURL(sha256: artifact.sha256)
        clearLoopback()
        let server = LoopbackCacheServer(
            appcastBytes: appcastData,
            artifactSHA256: artifact.sha256,
            artifactFileURL: fileURL,
            originalFilename: artifact.payload.url.lastPathComponent,
            expectedRemoteURL: artifact.payload.url
        )
        do {
            _ = try await server.start()
        } catch {
            logger.error("Loopback cache server failed to start: \(error.localizedDescription, privacy: .public)")
            dispatch(.sparkleApplyFailed(generation: generation, needsAdminAuthorization: needsAdminAuthorization))
            return
        }
        guard let feedURL = server.feedURL, let artifactURL = server.artifactURL else {
            server.stop()
            dispatch(.sparkleApplyFailed(generation: generation, needsAdminAuthorization: needsAdminAuthorization))
            return
        }
        loopback = server
        routeBox.set(LoopbackRouteBox.Route(
            targetBuild: artifact.build,
            feedURL: feedURL,
            expectedRemoteURL: artifact.payload.url,
            localArtifactURL: artifactURL
        ))
        activeApplyGeneration = generation
        activeApplyBuild = artifact.build

        driver.shouldInstallSilently = { [weak self] foundBuild in
            if let foundBuild, foundBuild != artifact.build {
                self?.failActiveSparkleApply(generation: generation)
                return false
            }
            return true
        }
        driver.onUpToDate = { [weak self] in
            self?.failActiveSparkleApply(generation: generation)
        }
        driver.onError = { [weak self] error in
            let ns = error as NSError
            self?.lastErrorCode = ns.code
            self?.failActiveSparkleApply(generation: generation)
        }

        relaunchWait?.cancel()
        relaunchWait = Task { [weak self] in
            try? await Task.sleep(for: self?.relaunchGrace ?? .seconds(90))
            guard !Task.isCancelled else { return }
            self?.failActiveSparkleApply(generation: generation)
        }

        updater.checkForUpdatesInBackground()
    }

    private func clearLoopback() {
        routeBox.set(nil)
        loopback?.stop()
        loopback = nil
    }

    private func failActiveSparkleApply(generation: UInt64) {
        guard activeApplyGeneration == generation else { return }
        activeApplyGeneration = nil
        activeApplyBuild = nil
        relaunchWait?.cancel()
        relaunchWait = nil
        clearLoopback()
        dispatch(.sparkleApplyFailed(generation: generation, needsAdminAuthorization: needsAdminAuthorization))
    }

    /// Resolves a verified full `.tar.xz`/`.zip` archive (fetching from the signed appcast if only a `.delta` was staged),
    /// launches `SideARecovery --apply`, waits for its `READY\n` signal after full validation + LKG snapshot,
    /// and ONLY THEN terminates Side A; any failure dispatches `.recoveryApplyFailed(generation:)`.
    private func performRecoveryApply(generation: UInt64, artifact: CachedUpdateArtifact, trigger: UpdaterFSM.ApplyTrigger) async {
        guard let publicKeyBase64 else {
            dispatch(.recoveryApplyFailed(generation: generation))
            return
        }
        let appURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let helperSource = appURL.appendingPathComponent("Contents/Helpers/SideARecovery")
        guard FileManager.default.isExecutableFile(atPath: helperSource.path) else {
            logger.error("SideARecovery helper missing from bundle.")
            dispatch(.recoveryApplyFailed(generation: generation))
            return
        }

        // Resolve full archive (.tar.xz or .zip) so SideARecovery has zero dependency on Sparkle binaries.
        let fullArtifact: CachedUpdateArtifact
        let format: String
        if artifact.payload.kind == .full, let detected = ArtifactStager.archiveFormat(for: artifact.payload.url) {
            fullArtifact = artifact
            format = detected
        } else if let appcast = await stager.cachedSignedAppcast(),
                  let item = appcast.items.first(where: { $0.build == artifact.build }),
                  let fullEnclosure = item.enclosure,
                  let detected = ArtifactStager.archiveFormat(for: fullEnclosure.url) {
            if let hit = await stager.lookupCached(item: item, payload: fullEnclosure, publicKeyBase64: publicKeyBase64) {
                fullArtifact = hit
                format = detected
            } else {
                // Keep PoolProxy serving while fetching the fallback full archive over the network, then re-drain before swap.
                cancelPoolDrain()
                do {
                    fullArtifact = try await stager.downloadAndVerify(item: item, payload: fullEnclosure, publicKeyBase64: publicKeyBase64)
                    format = detected
                } catch {
                    logger.error("Failed to fetch full archive for SideARecovery: \(error.localizedDescription, privacy: .public)")
                    dispatch(.recoveryApplyFailed(generation: generation))
                    return
                }
                if trigger == .silent && hold != nil {
                    dispatch(.quietEligibilityLost(generation: generation))
                    return
                }
                let drained = await drainPool(UpdatePolicy.poolDrainTimeoutSeconds)
                if !drained && trigger == .silent {
                    dispatch(.recoveryApplyFailed(generation: generation))
                    return
                }
                if trigger == .silent && hold != nil {
                    dispatch(.quietEligibilityLost(generation: generation))
                    return
                }
            }
        } else {
            logger.error("No full archive available in signed appcast for SideARecovery.")
            dispatch(.recoveryApplyFailed(generation: generation))
            return
        }

        let artifactURL = await stager.cachedFileURL(sha256: fullArtifact.sha256)
        let trampolineDir = healthStore.trampolineDirectoryURL
        let trampoline = trampolineDir.appendingPathComponent("SideARecovery-\(UUID().uuidString.prefix(8))")
        do {
            try FileManager.default.createDirectory(at: trampolineDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.copyItem(at: helperSource, to: trampoline)

            let myPID = ProcessInfo.processInfo.processIdentifier
            let myStart = AppCopies.processStartMicros(myPID) ?? 0
            let process = Process()
            process.executableURL = trampoline
            process.arguments = [
                "--apply",
                "--artifact", artifactURL.path,
                "--format", format,
                "--signature", fullArtifact.payload.edSignature,
                "--expected-length", String(fullArtifact.payload.length),
                "--public-key", publicKeyBase64,
                "--target-build", fullArtifact.build,
                "--target-version", fullArtifact.version,
                "--app", appURL.path,
                "--updates-root", updatesRoot.path,
                "--parent-pid", String(myPID),
                "--parent-start", String(myStart),
                "--relaunch", trigger == .appQuit ? "0" : "1",
            ]
            let readyPipe = Pipe()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = readyPipe
            process.standardError = FileHandle.nullDevice
            try process.run()

            // Wait for SideARecovery to finish Ed25519 verification, extraction, code-sign validation, and LKG snapshot.
            let isReady = await Self.awaitRecoveryReady(pipe: readyPipe, process: process, timeoutSeconds: 60)
            guard isReady else {
                if process.isRunning { process.terminate() }
                logger.error("SideARecovery did not report READY; reverting update handoff.")
                dispatch(.recoveryApplyFailed(generation: generation))
                return
            }
            if trigger == .silent && hold != nil {
                if process.isRunning { process.terminate() }
                dispatch(.quietEligibilityLost(generation: generation))
                return
            }

            dispatch(.swapAndRelaunchDispatched(generation: generation))
            if trigger != .appQuit {
                NSApp.terminate(nil)
            }
        } catch {
            logger.error("Failed to launch SideARecovery: \(error.localizedDescription, privacy: .public)")
            dispatch(.recoveryApplyFailed(generation: generation))
        }
    }

    private nonisolated static func awaitRecoveryReady(pipe: Pipe, process: Process, timeoutSeconds: Double) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(decoding: data, as: UTF8.self)
                return text.contains("READY")
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            if !first && process.isRunning {
                process.terminate()
            }
            return first
        }
    }

    /// Synchronous quit-time update path invoked inside `NSApplication.willTerminateNotification`.
    /// Only runs when a verified full `.tar.xz`/`.zip` archive is already cached on disk and the bundle is writable
    /// without admin authorization, so no async network or modal work is attempted during process termination.
    private func performSynchronousQuitInstallIfReady() {
        guard enabled,
              fsm.relaunchCount == 0,
              let publicKeyBase64,
              case .writable = cachedLocationStatus,
              let quitReady = cachedQuitInstall,
              fsm.readyArtifact?.build == quitReady.artifact.build,
              FileManager.default.fileExists(atPath: quitReady.fileURL.path) else {
            return
        }
        let appURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let helperSource = appURL.appendingPathComponent("Contents/Helpers/SideARecovery")
        guard FileManager.default.isExecutableFile(atPath: helperSource.path) else { return }

        dispatch(.appWillTerminate)
        // Bail if another trigger (e.g. a silent handoff) already owns the transition.
        guard case .quiescingHandoff(_, trigger: .appQuit, _) = fsm.phase else { return }
        dispatch(.handoffReady(generation: fsm.generation))
        guard case .applyingRecovery(_, trigger: .appQuit, _) = fsm.phase else { return }

        let trampolineDir = healthStore.trampolineDirectoryURL
        let trampoline = trampolineDir.appendingPathComponent("SideARecovery-quit-\(UUID().uuidString.prefix(8))")
        do {
            try FileManager.default.createDirectory(at: trampolineDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.copyItem(at: helperSource, to: trampoline)
            let myPID = ProcessInfo.processInfo.processIdentifier
            let myStart = AppCopies.processStartMicros(myPID) ?? 0
            let process = Process()
            process.executableURL = trampoline
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.arguments = [
                "--apply",
                "--artifact", quitReady.fileURL.path,
                "--format", quitReady.format,
                "--signature", quitReady.artifact.payload.edSignature,
                "--expected-length", String(quitReady.artifact.payload.length),
                "--public-key", publicKeyBase64,
                "--target-build", quitReady.artifact.build,
                "--target-version", quitReady.artifact.version,
                "--app", appURL.path,
                "--updates-root", updatesRoot.path,
                "--parent-pid", String(myPID),
                "--parent-start", String(myStart),
                "--relaunch", "0",
            ]
            try process.run()
        } catch {
            logger.error("Failed to start synchronous quit-time SideARecovery: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func executeRollbackNow(sentinel: UpdateHealthSentinel) {
        Task { @MainActor [weak self] in
            await self?.performRollbackNow(sentinel: sentinel)
        }
    }

    private func performRollbackNow(sentinel: UpdateHealthSentinel) async {
        let appURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let helperSource = appURL.appendingPathComponent("Contents/Helpers/SideARecovery")
        guard FileManager.default.isExecutableFile(atPath: helperSource.path) else {
            abortFailedRollback(sentinel: sentinel)
            return
        }
        let trampolineDir = healthStore.trampolineDirectoryURL
        let trampoline = trampolineDir.appendingPathComponent("SideARecovery-rb-\(UUID().uuidString.prefix(8))")
        do {
            try FileManager.default.createDirectory(at: trampolineDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.copyItem(at: helperSource, to: trampoline)
            let myPID = ProcessInfo.processInfo.processIdentifier
            let myStart = AppCopies.processStartMicros(myPID) ?? 0
            AppCopies.markRelaunching(targetBuild: sentinel.lkgBuild, isRollback: true)
            let readyPipe = Pipe()
            let process = Process()
            process.executableURL = trampoline
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = readyPipe
            process.standardError = FileHandle.nullDevice
            process.arguments = [
                "--rollback",
                "--app", appURL.path,
                "--updates-root", updatesRoot.path,
                "--bad-build", sentinel.targetBuild,
                "--parent-pid", String(myPID),
                "--parent-start", String(myStart),
                "--relaunch", "1",
            ]
            try process.run()
            // Only terminate once SideARecovery confirms the LKG bundle is valid and staged beside the app.
            let isReady = await Self.awaitRecoveryReady(pipe: readyPipe, process: process, timeoutSeconds: 30)
            guard isReady else {
                if process.isRunning { process.terminate() }
                logger.error("SideARecovery --rollback did not report READY; clearing crash-loop sentinel.")
                abortFailedRollback(sentinel: sentinel)
                return
            }
            NSApp.terminate(nil)
        } catch {
            logger.error("Failed to start LKG rollback: \(error.localizedDescription, privacy: .public)")
            abortFailedRollback(sentinel: sentinel)
        }
    }

    private func abortFailedRollback(sentinel: UpdateHealthSentinel) {
        AppCopies.clearRelaunchMarker()
        dispatch(.rollbackCompleted(restoredBuild: build, blacklistedBuild: sentinel.targetBuild))
        evaluateBundleLocationOnLaunch()
        scheduleChecks()
    }

    /// Launches `SideARecovery --watch` to monitor startup health after a normal Sparkle install so dyld or early
    /// initialization crashes still trigger automatic atomic LKG rollback.
    private func spawnSparkleStartupWatcher(targetBuild: String) {
        let appURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let helperSource = appURL.appendingPathComponent("Contents/Helpers/SideARecovery")
        guard appURL.pathExtension == "app", FileManager.default.isExecutableFile(atPath: helperSource.path) else { return }
        let trampolineDir = healthStore.trampolineDirectoryURL
        let trampoline = trampolineDir.appendingPathComponent("SideARecovery-watch-\(UUID().uuidString.prefix(8))")
        do {
            try FileManager.default.createDirectory(at: trampolineDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.copyItem(at: helperSource, to: trampoline)
            let myPID = ProcessInfo.processInfo.processIdentifier
            let myStart = AppCopies.processStartMicros(myPID) ?? 0
            let process = Process()
            process.executableURL = trampoline
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.arguments = [
                "--watch",
                "--app", appURL.path,
                "--updates-root", updatesRoot.path,
                "--target-build", targetBuild,
                "--parent-pid", String(myPID),
                "--parent-start", String(myStart),
            ]
            try process.run()
        } catch {
            logger.error("Failed to launch Sparkle startup watcher: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Non-Blocking Prompts

    private func presentQuitRefreshHUD(artifact: CachedUpdateArtifact, refreshing: Bool) {
        promptPanel.show(
            mode: .quitAndRefresh(version: artifact.version, isCritical: artifact.isCritical, refreshing: refreshing),
            callbacks: UpdatePromptPanel.Callbacks(
                onPrimary: { [weak self] in self?.dispatch(.userClickedQuitAndRefresh) },
                onSecondary: { [weak self] in self?.dispatch(.userClickedLater) },
                onReleaseNotes: { NSWorkspace.shared.open(UpdateHistory.notes(artifact.version)) }
            )
        )
    }

    private func presentRelocationPrompt() {
        let reason: AppCopies.BundleLocationStatus.RelocationReason = {
            if case .needsRelocation(let why) = cachedLocationStatus { return why }
            return .outsideApplications
        }()
        promptPanel.show(
            mode: .relocate(reason: reason, moving: false),
            callbacks: UpdatePromptPanel.Callbacks(
                onPrimary: { [weak self] in
                    Task { @MainActor [weak self] in await self?.performRelocation(customFolder: nil) }
                },
                onSecondary: { [weak self] in
                    guard let self else { return }
                    AppCopies.snoozeRelocation(defaults: self.defaults)
                    self.promptPanel.dismiss()
                    self.dispatch(.relocationDeferred)
                },
                onReleaseNotes: {}
            )
        )
    }

    private func performRelocation(customFolder: URL?) async {
        let reason: AppCopies.BundleLocationStatus.RelocationReason = {
            if case .needsRelocation(let why) = cachedLocationStatus { return why }
            return .outsideApplications
        }()
        promptPanel.show(
            mode: .relocate(reason: reason, moving: true),
            callbacks: UpdatePromptPanel.Callbacks(onPrimary: {}, onSecondary: {}, onReleaseNotes: {})
        )
        do {
            try await AppCopies.relocateToApplications(customFolder: customFolder, defaults: defaults) { [weak self] in
                self?.willRelaunch?()
            }
            refreshLocationStatus()
            dispatch(.relocationSucceeded)
        } catch {
            logger.error("App relocation failed: \(error.localizedDescription, privacy: .public)")
            cancelRelaunchHandoff?()
            promptPanel.dismiss()
            if case .noWritableDestination = error as? AppCopies.RelocationError {
                cachedLocationStatus = .unwritableEverywhere
                syncPublishedState()
            }
            dispatch(.relocationDeferred)
        }
    }

    // MARK: - Sparkle Setup & SPUUpdaterDelegate

    private func configureSparkle() {
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        // Updates owns scheduling and staging so Sparkle never stalls a background session or writes SUSkippedVersion.
        updater.automaticallyChecksForUpdates = false
        updater.automaticallyDownloadsUpdates = false
        do {
            try updater.start()
        } catch {
            logger.error("Sparkle failed to start (will rely on SideARecovery): \(error.localizedDescription, privacy: .public)")
        }
        self.updater = updater
    }

    private func resetSparkleState() {
        clearLoopback()
        if let bundleID = Bundle.main.bundleIdentifier {
            let caches = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/\(bundleID)/org.sparkle-project.Sparkle", isDirectory: true)
            try? FileManager.default.removeItem(at: caches)
        }
        defaults.removeObject(forKey: Self.skippedVersionKey)
        if enabled { configureSparkle() }
    }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        routeBox.feedURLString()
    }

    nonisolated func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool {
        false
    }

    nonisolated func bestValidUpdate(in appcast: SUAppcast, for updater: SPUUpdater) -> SUAppcastItem? {
        guard let target = routeBox.targetBuild() else { return nil }
        return appcast.items.first { $0.versionString == target }
    }

    nonisolated func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        if let localArtifact = routeBox.redirect(requestURL: request.url) {
            request.url = localArtifact
        } else if routeBox.hasActiveRoute() {
            // Never allow Sparkle to fall back to a remote URL for an unpinned/blacklisted build.
            request.url = URL(string: "http://127.0.0.1:0/unpinned-update-blocked")
            Task { @MainActor [weak self] in
                if let gen = self?.activeApplyGeneration {
                    self?.failActiveSparkleApply(generation: gen)
                }
            }
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        false
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        let code = (error as NSError).code
        MainActor.assumeIsolated {
            if let gen = activeApplyGeneration {
                if code != 1001 { lastErrorCode = code }
                failActiveSparkleApply(generation: gen)
            } else {
                if code != 1001 { lastErrorCode = code }
                clearLoopback()
            }
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        MainActor.assumeIsolated {
            if let gen = activeApplyGeneration {
                // Sparkle finished the cycle without calling updaterWillRelaunchApplication: fail fast so pool isn't held drained.
                failActiveSparkleApply(generation: gen)
            } else {
                clearLoopback()
            }
        }
    }

    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        MainActor.assumeIsolated {
            // Keep relaunchWait and activeApplyGeneration armed until NSApplication.willTerminateNotification fires,
            // because Sparkle invokes this callback BEFORE stage-two installer termination completes.
            if let targetBuild = activeApplyBuild {
                spawnSparkleStartupWatcher(targetBuild: targetBuild)
            }
        }
    }

    // MARK: - Scheduling, Watchdogs & Observers

    private func evaluateBundleLocationOnLaunch() {
        switch cachedLocationStatus {
        case .needsRelocation:
            if AppCopies.shouldOfferRelocation(defaults: defaults) {
                dispatch(.bundleNotWritable)
            }
        case .unwritableEverywhere:
            needsWritableFolder = true
        case .writable, .needsAdminAuthorization:
            break
        }
    }

    private func armStartupHealthWatchdog() {
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(UpdatePolicy.healthConfirmSeconds))
            guard !Task.isCancelled, let self else { return }
            self.dispatch(.healthCheckPassed)
            await self.stager.pruneCache(keepingBuild: nil)
            self.healthStore.pruneTrampolines()
            self.evaluateBundleLocationOnLaunch()
            self.scheduleChecks()
        }
    }

    private func scheduleChecks() {
        scheduleTicker?.invalidate()
        let timer = Timer(timeInterval: UpdateSchedule.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        scheduleTicker = timer

        observers.observe(NSWorkspace.didWakeNotification, center: NSWorkspace.shared.notificationCenter, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }

        // Run an initial background feed check shortly after launch rather than waiting for the first periodic tick.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            self?.checkIfDue()
        }
    }

    private func observeTerminationAndPresence() {
        guard !terminationObserved else { return }
        terminationObserved = true
        observers.observe(NSWorkspace.screensDidSleepNotification, center: NSWorkspace.shared.notificationCenter, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.installIfQuiet() }
        }
        observers.observe(NSApplication.willTerminateNotification, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let gen = self.activeApplyGeneration {
                    self.activeApplyGeneration = nil
                    self.activeApplyBuild = nil
                    self.relaunchWait?.cancel()
                    self.relaunchWait = nil
                    self.clearLoopback()
                    self.dispatch(.swapAndRelaunchDispatched(generation: gen))
                    return
                }
                if case .verifyingHealth = self.fsm.phase {
                    self.healthStore.markCleanExit(installedBuild: self.build)
                    return
                }
                self.performSynchronousQuitInstallIfReady()
            }
        }
    }

    private func refreshQuietWatcher() {
        quietTicker?.invalidate()
        quietTicker = nil
        guard case .stagedQuietWait = fsm.phase else { return }
        let timer = Timer(timeInterval: QuietInstall.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.installIfQuiet() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        quietTicker = timer
    }

    private func monotonicNow() -> Double {
        let elapsed = ContinuousClock.now - clockStart
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return seconds + nowOffset
    }

    /// Test hook to advance the monotonic clock deterministically.
    func advanceClock(by seconds: Double) {
        nowOffset += seconds
    }
}

extension AccountStore {
    var relaunchActivity: QuietInstall.Activity {
        var busy: [String] = []
        if !signingIn.isEmpty || !adopting.isEmpty { busy.append("a sign-in") }
        if !waking.isEmpty { busy.append("a login renewal") }
        if bridgeChanges > 0 { busy.append("an account change") }
        if poolTesting { busy.append("a pool test") }
        if island.replying != nil { busy.append("a reply in the island") }
        // Session text drafts already persist atomically to runtime/session-drafts.json; only unsaved attachments block.
        if sessions.attachments.values.contains(where: { !$0.isEmpty }) { busy.append("an unsent attachment") }
        if remote.pairing != nil { busy.append("pairing a phone") }
        if remote.calls.onCall { busy.append("a phone call") }
        if remote.screen.watcher != nil { busy.append("screen sharing") }
        if keepAwake.busy { busy.append("Keep Awake's helper") }
        return QuietInstall.Activity(pending: island.pending.count, poolInFlight: pool?.inFlight ?? 0, busy: busy)
    }
}

struct UpdateButton: View {
    @ObservedObject var updates: Updates
    var body: some View {
        Button(updates.fsm.readyArtifact != nil ? "Quit & Refresh" : "Check for Updates…") {
            updates.install()
        }
        .disabled(!updates.canUpdate)
    }
}
