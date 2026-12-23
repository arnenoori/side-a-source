import Foundation

/// Persisted post-update startup health record used for crash-loop detection and atomic APFS LKG rollback.
public struct UpdateHealthSentinel: Codable, Equatable, Sendable {
    public let targetBuild: String
    public let targetVersion: String
    public let lkgBuild: String
    public let lkgVersion: String
    public var launchCount: Int
    public let updatedAt: Double
    /// True when the app exited cleanly during the startup health window so clean early quits never count as crashes.
    public var cleanExit: Bool?

    public init(
        targetBuild: String,
        targetVersion: String,
        lkgBuild: String,
        lkgVersion: String,
        launchCount: Int = 0,
        updatedAt: Double,
        cleanExit: Bool? = nil
    ) {
        self.targetBuild = targetBuild
        self.targetVersion = targetVersion
        self.lkgBuild = lkgBuild
        self.lkgVersion = lkgVersion
        self.launchCount = launchCount
        self.updatedAt = updatedAt
        self.cleanExit = cleanExit
    }
}

/// Verified artifact sitting in the content-addressed local cache (`updates/cache/<sha256>`).
public struct CachedUpdateArtifact: Codable, Equatable, Hashable, Sendable {
    public let build: String
    public let version: String
    public let sha256: String
    public let payload: UpdatePayload
    public let isCritical: Bool
    public let releaseNotes: String?

    public init(
        build: String,
        version: String,
        sha256: String,
        payload: UpdatePayload,
        isCritical: Bool = false,
        releaseNotes: String? = nil
    ) {
        self.build = build
        self.version = version
        self.sha256 = sha256
        self.payload = payload
        self.isCritical = isCritical
        self.releaseNotes = releaseNotes
    }
}

/// Pure quiescence & schedule policy for silent auto-updates and bounded deferral.
public enum UpdatePolicy: Sendable {
    /// Quiet idle threshold when screen is unlocked (10 minutes).
    public static let quietIdleSeconds: TimeInterval = 10 * 60
    /// Deferral bound before surfacing the non-blocking Quit & Refresh HUD (4 hours).
    public static let deferralBoundSeconds: TimeInterval = 4 * 3600
    /// Deferral bound for critical security updates (15 minutes).
    public static let criticalDeferralBoundSeconds: TimeInterval = 15 * 60
    /// Snooze duration when the user clicks "Later" (4 hours).
    public static let snoozeSeconds: TimeInterval = 4 * 3600
    /// Standard conditional feed check cadence (1 hour).
    public static let feedCheckInterval: TimeInterval = 3600
    /// Wall-clock poll tick (5 minutes).
    public static let scheduleTickInterval: TimeInterval = 5 * 60
    /// Pool drain timeout before aborting a silent apply or forcing user-initiated close.
    public static let poolDrainTimeoutSeconds: TimeInterval = 5
    /// Startup health confirmation window after an update relaunch.
    public static let healthConfirmSeconds: TimeInterval = 10
    /// Consecutive Sparkle failures before escalating to the isolated recovery updater.
    public static let maxSparkleRetries = 2
    /// Startup crashes before rolling back to the last-known-good bundle.
    public static let maxStartupCrashes = 2

    /// Bounded exponential retry backoff: 60s -> 300s -> 900s -> 3600s.
    public static func retryBackoff(failures: Int) -> TimeInterval {
        switch failures {
        case ...0: return 0
        case 1: return 60
        case 2: return 5 * 60
        case 3: return 15 * 60
        default: return 60 * 60
        }
    }

    public static func deferralBound(isCritical: Bool) -> TimeInterval {
        isCritical ? criticalDeferralBoundSeconds : deferralBoundSeconds
    }
}

/// Single-source-of-truth finite-state machine for macOS updates.
/// Pure reducer: takes an `Event` and monotonic timestamp, mutates `state`, and returns `Effect` commands.
public struct UpdaterFSM: Equatable, Sendable {
    public enum ApplyTrigger: String, Equatable, Sendable {
        case silent
        case userPrompt
        case appQuit
    }

    public struct StageTiming: Equatable, Sendable {
        public let stagedAt: Double
        public let deferStartAt: Double
        /// Monotonic deadline until which the Quit & Refresh HUD stays snoozed after clicking "Later".
        public let promptSnoozedUntil: Double?

        public init(stagedAt: Double, deferStartAt: Double, promptSnoozedUntil: Double? = nil) {
            self.stagedAt = stagedAt
            self.deferStartAt = deferStartAt
            self.promptSnoozedUntil = promptSnoozedUntil
        }
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case relocating
        case checkingFeed(userInitiated: Bool)
        case downloading(item: SignedAppcastItem, payload: UpdatePayload, userInitiated: Bool)
        case stagedQuietWait(artifact: CachedUpdateArtifact, timing: StageTiming)
        case promptingQuitRefresh(artifact: CachedUpdateArtifact, timing: StageTiming)
        case quiescingHandoff(artifact: CachedUpdateArtifact, trigger: ApplyTrigger, timing: StageTiming)
        case applyingSparkle(artifact: CachedUpdateArtifact, trigger: ApplyTrigger, timing: StageTiming)
        case applyingRecovery(artifact: CachedUpdateArtifact, trigger: ApplyTrigger, timing: StageTiming)
        case verifyingHealth(sentinel: UpdateHealthSentinel)
        case rollingBack(sentinel: UpdateHealthSentinel)
    }

    public enum Event: Equatable, Sendable {
        case bundleNotWritable
        case relocationSucceeded
        case relocationDeferred
        case checkRequested(userInitiated: Bool)
        case feedNotModified(generation: UInt64)
        case feedUpToDate(generation: UInt64)
        case feedSignatureInvalid(generation: UInt64)
        case feedNetworkFailed(generation: UInt64)
        case feedFound(generation: UInt64, item: SignedAppcastItem, payload: UpdatePayload, cachedArtifact: CachedUpdateArtifact?)
        case downloadCompleted(generation: UInt64, artifact: CachedUpdateArtifact)
        case downloadFailed(generation: UInt64, fallbackFullPayload: UpdatePayload?)
        case feedSuperseded(item: SignedAppcastItem, payload: UpdatePayload)
        case quietTick(quiescent: Bool, automaticallyUpdates: Bool, needsAdminAuthorization: Bool = false)
        case userClickedQuitAndRefresh
        case userClickedLater
        case appWillTerminate
        case handoffReady(generation: UInt64, needsAdminAuthorization: Bool = false)
        case handoffDrainTimedOut(generation: UInt64)
        case quietEligibilityLost(generation: UInt64)
        case sparkleApplyFailed(generation: UInt64, needsAdminAuthorization: Bool = false)
        case recoveryApplyFailed(generation: UInt64)
        case swapAndRelaunchDispatched(generation: UInt64)
        case healthCheckPassed
        case startupCrashObserved
        case rollbackCompleted(restoredBuild: String, blacklistedBuild: String)
        case abruptCrashReset(persistedSentinel: UpdateHealthSentinel?)
    }

    public enum Effect: Equatable, Sendable {
        case presentRelocationPrompt
        case fetchSignedFeed(generation: UInt64, userInitiated: Bool)
        case downloadPayload(generation: UInt64, item: SignedAppcastItem, payload: UpdatePayload)
        case cancelActiveDownload(oldGeneration: UInt64)
        case evictStagedArtifact(build: String)
        case presentQuitAndRefreshHUD(artifact: CachedUpdateArtifact)
        case dismissQuitAndRefreshHUD
        case beginHandoffBarrier(generation: UInt64, artifact: CachedUpdateArtifact, trigger: ApplyTrigger)
        case revertHandoffBarrier
        case executeSparkleApply(generation: UInt64, artifact: CachedUpdateArtifact, trigger: ApplyTrigger)
        case resetSparkleCacheAndRecreateUpdater
        case executeRecoveryApply(generation: UInt64, artifact: CachedUpdateArtifact, trigger: ApplyTrigger)
        case persistHealthSentinel(UpdateHealthSentinel)
        case clearHealthSentinel
        case recordBlacklistedBuild(String)
        case executeAtomicRollback(sentinel: UpdateHealthSentinel)
        case showUpToDateFeedback
    }

    public private(set) var installedBuild: String
    public private(set) var installedVersion: String
    public private(set) var appWritable: Bool
    public private(set) var phase: Phase
    public private(set) var generation: UInt64 = 0
    public private(set) var relaunchCount = 0
    public private(set) var sparkleFailures = 0
    public private(set) var applyFailures = 0
    public private(set) var consecutiveNetworkFailures = 0
    public private(set) var nextRetryAt: Double?
    public private(set) var lastCheckedAt: Double?
    public private(set) var quiescenceCommitted = false
    public private(set) var keepAwakeHandingOff = false
    public private(set) var blacklistedBuilds: Set<String>
    public private(set) var rolledBackFrom: String?

    public init(
        installedBuild: String,
        installedVersion: String? = nil,
        appWritable: Bool = true,
        pendingSentinel: UpdateHealthSentinel? = nil,
        rollbackRequired: Bool = false,
        blacklistedBuilds: Set<String> = []
    ) {
        self.installedBuild = installedBuild
        self.installedVersion = installedVersion ?? installedBuild
        self.appWritable = appWritable
        self.blacklistedBuilds = blacklistedBuilds
        if let pendingSentinel, pendingSentinel.targetBuild == installedBuild {
            self.phase = rollbackRequired ? .rollingBack(sentinel: pendingSentinel) : .verifyingHealth(sentinel: pendingSentinel)
        } else {
            self.phase = .idle
        }
    }

    /// The staged/ready artifact if one is verified and waiting for apply or prompt.
    public var readyArtifact: CachedUpdateArtifact? {
        switch phase {
        case .stagedQuietWait(let artifact, _),
             .promptingQuitRefresh(let artifact, _),
             .quiescingHandoff(let artifact, _, _),
             .applyingSparkle(let artifact, _, _),
             .applyingRecovery(let artifact, _, _):
            return artifact
        default:
            return nil
        }
    }

    /// Whether a feed check is currently due based on monotonic elapsed time and backoff.
    public func isCheckDue(now: Double) -> Bool {
        guard appWritable else { return false }
        switch phase {
        case .verifyingHealth, .rollingBack, .checkingFeed, .quiescingHandoff, .applyingSparkle, .applyingRecovery:
            return false
        default:
            break
        }
        if let nextRetryAt, now < nextRetryAt { return false }
        guard let lastCheckedAt else { return true }
        let elapsed = now - lastCheckedAt
        return elapsed < 0 || elapsed >= UpdatePolicy.feedCheckInterval
    }

    /// Records a completed conditional feed poll (HTTP 200 or 304) without changing phase,
    /// e.g. an hourly supersession check while an update is already staged.
    public mutating func recordFeedCheck(now: Double) {
        lastCheckedAt = now
        consecutiveNetworkFailures = 0
        nextRetryAt = nil
    }

    /// Pure deterministic transition reducer. Every async callback is fenced by `generation`.
    public mutating func handle(_ event: Event, now: Double) -> [Effect] {
        switch event {
        case .bundleNotWritable:
            appWritable = false
            guard phase == .idle else { return [] }
            phase = .relocating
            return [.presentRelocationPrompt]

        case .relocationSucceeded:
            appWritable = true
            if phase == .relocating { phase = .idle }
            return []

        case .relocationDeferred:
            if phase == .relocating { phase = .idle }
            return []

        case .checkRequested(let userInitiated):
            return handleCheckRequested(userInitiated: userInitiated)

        case .feedNotModified(let gen), .feedUpToDate(let gen):
            guard gen == generation, case .checkingFeed(let userInitiated) = phase else { return [] }
            lastCheckedAt = now
            consecutiveNetworkFailures = 0
            nextRetryAt = nil
            phase = .idle
            return userInitiated ? [.showUpToDateFeedback] : []

        case .feedSignatureInvalid(let gen), .feedNetworkFailed(let gen):
            guard gen == generation, case .checkingFeed = phase else { return [] }
            consecutiveNetworkFailures += 1
            nextRetryAt = now + UpdatePolicy.retryBackoff(failures: consecutiveNetworkFailures)
            phase = .idle
            return []

        case .feedFound(let gen, let item, let payload, let cachedArtifact):
            return handleFeedFound(gen: gen, item: item, payload: payload, cachedArtifact: cachedArtifact, now: now)

        case .downloadCompleted(let gen, let artifact):
            guard gen == generation, case .downloading(let item, _, let userInitiated) = phase,
                  artifact.build == item.build else { return [] }
            consecutiveNetworkFailures = 0
            nextRetryAt = nil
            let timing = StageTiming(stagedAt: now, deferStartAt: now)
            if userInitiated {
                phase = .promptingQuitRefresh(artifact: artifact, timing: timing)
                return [.presentQuitAndRefreshHUD(artifact: artifact)]
            }
            phase = .stagedQuietWait(artifact: artifact, timing: timing)
            return []

        case .downloadFailed(let gen, let fallbackFullPayload):
            guard gen == generation, case .downloading(let item, let currentPayload, let userInitiated) = phase else { return [] }
            if currentPayload.kind == .delta, let fallbackFullPayload {
                generation += 1
                phase = .downloading(item: item, payload: fallbackFullPayload, userInitiated: userInitiated)
                return [.downloadPayload(generation: generation, item: item, payload: fallbackFullPayload)]
            }
            consecutiveNetworkFailures += 1
            nextRetryAt = now + UpdatePolicy.retryBackoff(failures: consecutiveNetworkFailures)
            phase = .idle
            return []

        case .feedSuperseded(let item, let payload):
            return handleSupersession(item: item, payload: payload)

        case .quietTick(let quiescent, let automaticallyUpdates, let needsAdminAuthorization):
            return handleQuietTick(
                quiescent: quiescent,
                automaticallyUpdates: automaticallyUpdates,
                needsAdminAuthorization: needsAdminAuthorization,
                now: now
            )

        case .userClickedQuitAndRefresh:
            nextRetryAt = nil
            return enterHandoff(trigger: .userPrompt)

        case .userClickedLater:
            guard case .promptingQuitRefresh(let artifact, let timing) = phase else { return [] }
            phase = .stagedQuietWait(
                artifact: artifact,
                timing: StageTiming(stagedAt: timing.stagedAt, deferStartAt: now, promptSnoozedUntil: now + UpdatePolicy.snoozeSeconds)
            )
            return [.dismissQuitAndRefreshHUD]

        case .appWillTerminate:
            return enterHandoff(trigger: .appQuit)

        case .handoffReady, .handoffDrainTimedOut, .quietEligibilityLost, .sparkleApplyFailed, .recoveryApplyFailed,
             .swapAndRelaunchDispatched, .healthCheckPassed, .startupCrashObserved, .rollbackCompleted, .abruptCrashReset:
            return handleApplyAndHealth(event, now: now)
        }
    }

    private mutating func handleApplyAndHealth(_ event: Event, now: Double) -> [Effect] {
        switch event {
        case .handoffReady(let gen, let needsAdminAuthorization):
            guard gen == generation, case .quiescingHandoff(let artifact, let trigger, let timing) = phase,
                  relaunchCount == 0 else { return [] }
            relaunchCount = 1
            let sentinel = UpdateHealthSentinel(
                targetBuild: artifact.build,
                targetVersion: artifact.version,
                lkgBuild: installedBuild,
                lkgVersion: installedVersion,
                launchCount: 0,
                updatedAt: now
            )
            // Quit-time updates run synchronously via SideARecovery (--relaunch 0) rather than async Sparkle XPC.
            // Never route admin-authorization installs into unprivileged SideARecovery.
            if !needsAdminAuthorization && (trigger == .appQuit || sparkleFailures >= UpdatePolicy.maxSparkleRetries) {
                phase = .applyingRecovery(artifact: artifact, trigger: trigger, timing: timing)
                return [.persistHealthSentinel(sentinel), .executeRecoveryApply(generation: generation, artifact: artifact, trigger: trigger)]
            }
            phase = .applyingSparkle(artifact: artifact, trigger: trigger, timing: timing)
            return [.persistHealthSentinel(sentinel), .executeSparkleApply(generation: generation, artifact: artifact, trigger: trigger)]

        case .handoffDrainTimedOut(let gen):
            guard gen == generation, case .quiescingHandoff(let artifact, let trigger, let timing) = phase,
                  trigger == .silent else { return [] }
            quiescenceCommitted = false
            keepAwakeHandingOff = false
            // Preserve original `timing` so drain timeouts cannot reset the 4-hour deferral bound.
            phase = .stagedQuietWait(artifact: artifact, timing: timing)
            return [.revertHandoffBarrier]

        case .quietEligibilityLost(let gen):
            guard gen == generation else { return [] }
            switch phase {
            case .quiescingHandoff(let artifact, .silent, let timing),
                 .applyingSparkle(let artifact, .silent, let timing),
                 .applyingRecovery(let artifact, .silent, let timing):
                quiescenceCommitted = false
                keepAwakeHandingOff = false
                relaunchCount = 0
                generation += 1
                phase = .stagedQuietWait(artifact: artifact, timing: timing)
                return [.dismissQuitAndRefreshHUD, .revertHandoffBarrier, .clearHealthSentinel]
            default:
                return []
            }

        case .sparkleApplyFailed(let gen, let needsAdminAuthorization):
            return handleSparkleApplyFailed(gen: gen, needsAdminAuthorization: needsAdminAuthorization, now: now)

        case .recoveryApplyFailed(let gen):
            return handleRecoveryApplyFailed(gen: gen, now: now)

        case .swapAndRelaunchDispatched(let gen):
            guard gen == generation else { return [] }
            switch phase {
            case .applyingSparkle(let artifact, _, _), .applyingRecovery(let artifact, _, _):
                let sentinel = UpdateHealthSentinel(
                    targetBuild: artifact.build,
                    targetVersion: artifact.version,
                    lkgBuild: installedBuild,
                    lkgVersion: installedVersion,
                    launchCount: 0,
                    updatedAt: now
                )
                installedBuild = artifact.build
                installedVersion = artifact.version
                quiescenceCommitted = false
                keepAwakeHandingOff = false
                relaunchCount = 0
                sparkleFailures = 0
                applyFailures = 0
                nextRetryAt = nil
                generation += 1
                phase = .verifyingHealth(sentinel: sentinel)
                return []
            default:
                return []
            }

        case .healthCheckPassed:
            guard case .verifyingHealth = phase else { return [] }
            phase = .idle
            return [.clearHealthSentinel]

        case .startupCrashObserved:
            guard case .verifyingHealth(var sentinel) = phase else { return [] }
            sentinel.launchCount += 1
            if sentinel.launchCount < UpdatePolicy.maxStartupCrashes {
                phase = .verifyingHealth(sentinel: sentinel)
                return [.persistHealthSentinel(sentinel)]
            }
            phase = .rollingBack(sentinel: sentinel)
            return [.persistHealthSentinel(sentinel), .executeAtomicRollback(sentinel: sentinel)]

        case .rollbackCompleted(let restoredBuild, let blacklistedBuild):
            guard case .rollingBack(let sentinel) = phase else { return [] }
            installedBuild = restoredBuild
            if restoredBuild == sentinel.lkgBuild {
                installedVersion = sentinel.lkgVersion
            }
            blacklistedBuilds.insert(blacklistedBuild)
            rolledBackFrom = blacklistedBuild
            phase = .idle
            return [.recordBlacklistedBuild(blacklistedBuild), .clearHealthSentinel]

        case .abruptCrashReset(let persistedSentinel):
            quiescenceCommitted = false
            keepAwakeHandingOff = false
            relaunchCount = 0
            sparkleFailures = 0
            applyFailures = 0
            generation += 1
            if let persistedSentinel, persistedSentinel.targetBuild == installedBuild {
                phase = .verifyingHealth(sentinel: persistedSentinel)
            } else {
                phase = .idle
            }
            return []

        default:
            return []
        }
    }

    private mutating func handleCheckRequested(userInitiated: Bool) -> [Effect] {
        guard appWritable else {
            if phase == .idle {
                phase = .relocating
                return [.presentRelocationPrompt]
            }
            return []
        }
        switch phase {
        case .idle:
            generation += 1
            relaunchCount = 0
            phase = .checkingFeed(userInitiated: userInitiated)
            return [.fetchSignedFeed(generation: generation, userInitiated: userInitiated)]
        case .stagedQuietWait(let artifact, let timing):
            if userInitiated {
                phase = .promptingQuitRefresh(artifact: artifact, timing: timing)
                return [.presentQuitAndRefreshHUD(artifact: artifact)]
            }
            return []
        case .promptingQuitRefresh(let artifact, _):
            return userInitiated ? [.presentQuitAndRefreshHUD(artifact: artifact)] : []
        default:
            return []
        }
    }

    private mutating func handleFeedFound(
        gen: UInt64,
        item: SignedAppcastItem,
        payload: UpdatePayload,
        cachedArtifact: CachedUpdateArtifact?,
        now: Double
    ) -> [Effect] {
        guard gen == generation, case .checkingFeed(let userInitiated) = phase else { return [] }
        lastCheckedAt = now
        consecutiveNetworkFailures = 0
        nextRetryAt = nil
        guard SignedAppcast.compareVersion(item.build, installedBuild) == .orderedDescending,
              !blacklistedBuilds.contains(item.build) else {
            phase = .idle
            return userInitiated ? [.showUpToDateFeedback] : []
        }
        sparkleFailures = 0
        applyFailures = 0
        if let cachedArtifact, cachedArtifact.build == item.build {
            let timing = StageTiming(stagedAt: now, deferStartAt: now)
            if userInitiated {
                phase = .promptingQuitRefresh(artifact: cachedArtifact, timing: timing)
                return [.presentQuitAndRefreshHUD(artifact: cachedArtifact)]
            }
            phase = .stagedQuietWait(artifact: cachedArtifact, timing: timing)
            return []
        }
        phase = .downloading(item: item, payload: payload, userInitiated: userInitiated)
        return [.downloadPayload(generation: generation, item: item, payload: payload)]
    }

    private mutating func handleSupersession(item: SignedAppcastItem, payload: UpdatePayload) -> [Effect] {
        guard !blacklistedBuilds.contains(item.build) else { return [] }
        switch phase {
        case .downloading(let current, _, let userInitiated):
            guard SignedAppcast.compareVersion(item.build, current.build) == .orderedDescending else { return [] }
            let oldGen = generation
            generation += 1
            sparkleFailures = 0
            applyFailures = 0
            relaunchCount = 0
            phase = .downloading(item: item, payload: payload, userInitiated: userInitiated)
            return [
                .cancelActiveDownload(oldGeneration: oldGen),
                .evictStagedArtifact(build: current.build),
                .downloadPayload(generation: generation, item: item, payload: payload),
            ]
        case .stagedQuietWait(let artifact, _):
            guard SignedAppcast.compareVersion(item.build, artifact.build) == .orderedDescending else { return [] }
            generation += 1
            sparkleFailures = 0
            applyFailures = 0
            relaunchCount = 0
            phase = .downloading(item: item, payload: payload, userInitiated: false)
            return [
                .evictStagedArtifact(build: artifact.build),
                .downloadPayload(generation: generation, item: item, payload: payload),
            ]
        case .promptingQuitRefresh(let artifact, _):
            guard SignedAppcast.compareVersion(item.build, artifact.build) == .orderedDescending else { return [] }
            generation += 1
            sparkleFailures = 0
            applyFailures = 0
            relaunchCount = 0
            phase = .downloading(item: item, payload: payload, userInitiated: true)
            return [
                .dismissQuitAndRefreshHUD,
                .evictStagedArtifact(build: artifact.build),
                .downloadPayload(generation: generation, item: item, payload: payload),
            ]
        default:
            return []
        }
    }

    private mutating func handleQuietTick(
        quiescent: Bool,
        automaticallyUpdates: Bool,
        needsAdminAuthorization: Bool,
        now: Double
    ) -> [Effect] {
        guard case .stagedQuietWait(let artifact, let timing) = phase else { return [] }
        let snoozed = timing.promptSnoozedUntil.map { now < $0 } ?? false
        // If updating requires admin elevation, never enter quiescingHandoff silently; escalate once not snoozed.
        if needsAdminAuthorization {
            guard !snoozed else { return [] }
            phase = .promptingQuitRefresh(artifact: artifact, timing: timing)
            return [.presentQuitAndRefreshHUD(artifact: artifact)]
        }
        let backoffClear = nextRetryAt.map { now >= $0 } ?? true
        if automaticallyUpdates && quiescent && backoffClear && relaunchCount == 0 {
            return enterHandoff(trigger: .silent)
        }
        guard !snoozed else { return [] }
        let elapsed = now - timing.deferStartAt
        let bound = UpdatePolicy.deferralBound(isCritical: artifact.isCritical)
        if elapsed >= bound {
            phase = .promptingQuitRefresh(artifact: artifact, timing: timing)
            return [.presentQuitAndRefreshHUD(artifact: artifact)]
        }
        return []
    }

    private mutating func enterHandoff(trigger: ApplyTrigger) -> [Effect] {
        guard relaunchCount == 0 else { return [] }
        let artifact: CachedUpdateArtifact
        let timing: StageTiming
        var effects: [Effect] = []
        switch phase {
        case .stagedQuietWait(let staged, let stagedTiming):
            artifact = staged
            timing = stagedTiming
        case .promptingQuitRefresh(let staged, let stagedTiming):
            artifact = staged
            timing = stagedTiming
            effects.append(.dismissQuitAndRefreshHUD)
        default:
            return []
        }
        generation += 1
        quiescenceCommitted = true
        keepAwakeHandingOff = trigger != .appQuit
        phase = .quiescingHandoff(artifact: artifact, trigger: trigger, timing: timing)
        effects.append(.beginHandoffBarrier(generation: generation, artifact: artifact, trigger: trigger))
        return effects
    }

    private mutating func handleSparkleApplyFailed(gen: UInt64, needsAdminAuthorization: Bool, now: Double) -> [Effect] {
        guard gen == generation, case .applyingSparkle(let artifact, let trigger, let timing) = phase else { return [] }
        if !needsAdminAuthorization {
            sparkleFailures += 1
            if sparkleFailures >= UpdatePolicy.maxSparkleRetries {
                phase = .applyingRecovery(artifact: artifact, trigger: trigger, timing: timing)
                return [.resetSparkleCacheAndRecreateUpdater, .executeRecoveryApply(generation: generation, artifact: artifact, trigger: trigger)]
            }
        }
        quiescenceCommitted = false
        keepAwakeHandingOff = false
        relaunchCount = 0
        generation += 1
        nextRetryAt = now + UpdatePolicy.retryBackoff(failures: max(sparkleFailures, 1))
        if trigger == .userPrompt {
            phase = .promptingQuitRefresh(artifact: artifact, timing: timing)
            return [.presentQuitAndRefreshHUD(artifact: artifact), .revertHandoffBarrier, .clearHealthSentinel, .resetSparkleCacheAndRecreateUpdater]
        }
        // Preserve original deferral timing across silent Sparkle retry backoff and dismiss any refreshing HUD.
        phase = .stagedQuietWait(artifact: artifact, timing: timing)
        return [.dismissQuitAndRefreshHUD, .revertHandoffBarrier, .clearHealthSentinel, .resetSparkleCacheAndRecreateUpdater]
    }

    private mutating func handleRecoveryApplyFailed(gen: UInt64, now: Double) -> [Effect] {
        guard gen == generation, case .applyingRecovery(let artifact, let trigger, let timing) = phase else { return [] }
        quiescenceCommitted = false
        keepAwakeHandingOff = false
        relaunchCount = 0
        generation += 1
        applyFailures += 1
        nextRetryAt = now + UpdatePolicy.retryBackoff(failures: applyFailures)
        if trigger == .userPrompt {
            phase = .promptingQuitRefresh(artifact: artifact, timing: timing)
            return [.presentQuitAndRefreshHUD(artifact: artifact), .revertHandoffBarrier, .clearHealthSentinel]
        }
        phase = .stagedQuietWait(artifact: artifact, timing: timing)
        return [.dismissQuitAndRefreshHUD, .revertHandoffBarrier, .clearHealthSentinel]
    }
}
