#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import SideACore
import Testing

private func makeSignedFixtureAppcast(privateKey: Curve25519.Signing.PrivateKey, itemsXML: String) throws -> Data {
    let xml = Data("""
    <?xml version="1.0" standalone="yes"?>
    <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
      <channel>
        <title>Side A</title>
        \(itemsXML)
      </channel>
    </rss>
    """.utf8)
    return try SparkleSignature.signAppcast(xml, privateKey: privateKey)
}

private func dummySig() -> String { Data(repeating: 0xAB, count: 64).base64EncodedString() }

private func makePayload(build: String, kind: UpdatePayload.Kind = .full, deltaFrom: String? = nil) -> UpdatePayload {
    let ext = kind == .delta ? "delta" : "tar.xz"
    return UpdatePayload(
        kind: kind,
        url: URL(fileURLWithPath: "/tmp/SideA-\(build).\(ext)"),
        length: kind == .delta ? 240_000 : 2_100_000,
        edSignature: dummySig(),
        deltaFrom: deltaFrom
    )
}

private func makeItem(build: String, critical: Bool = false) -> SignedAppcastItem {
    SignedAppcastItem(
        build: build,
        version: "0.5.\(build)",
        minimumSystemVersion: "14.0",
        isCritical: critical,
        enclosure: makePayload(build: build, kind: .full),
        deltas: [makePayload(build: build, kind: .delta, deltaFrom: "80")]
    )
}

private func makeArtifact(for item: SignedAppcastItem, payload: UpdatePayload) -> CachedUpdateArtifact {
    CachedUpdateArtifact(
        build: item.build,
        version: item.version,
        sha256: String(repeating: "a", count: 64),
        payload: payload,
        isCritical: item.isCritical
    )
}

private struct SeededRNG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(in range: Range<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func bool() -> Bool { (next() & 1) == 1 }
}

@Suite("Updater FSM & Signed Appcast Proofs")
struct UpdaterFSMTests {
    @Test func verifiesSignedAppcastEligibilityAndVersionEquality() throws {
        // Dotted numeric equality: "14.0.0" == "14.0".
        #expect(SignedAppcast.compareVersion("14.0.0", "14.0") == .orderedSame)
        #expect(SignedAppcast.compareVersion("14.0", "14.0.0") == .orderedSame)
        #expect(SignedAppcast.compareVersion("14.0.1", "14.0") == .orderedDescending)

        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
        let sig = dummySig()
        let signed = try makeSignedFixtureAppcast(privateKey: priv, itemsXML: """
        <item>
          <sparkle:version>90</sparkle:version>
          <sparkle:shortVersionString>0.6.0</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
          <enclosure url="https://example.com/SideA-0.6.0.tar.xz" length="2100000" sparkle:edSignature="\(sig)"/>
        </item>
        <item>
          <sparkle:version>86</sparkle:version>
          <sparkle:shortVersionString>0.5.78</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
          <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
          <enclosure url="https://example.com/SideA-0.5.78-arm64.tar.xz" length="1900000" sparkle:edSignature="\(sig)"/>
        </item>
        <item>
          <sparkle:version>85</sparkle:version>
          <sparkle:shortVersionString>0.5.77</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
          <enclosure url="https://example.com/SideA-0.5.77.tar.xz" length="2100000" sparkle:edSignature="\(sig)"/>
          <sparkle:deltas>
            <enclosure url="https://example.com/SideA85-83.delta" length="241000" sparkle:deltaFrom="83" sparkle:deltaFromSparkleExecutableSize="12345" sparkle:edSignature="\(sig)"/>
          </sparkle:deltas>
        </item>
        """)

        #if canImport(Darwin)
        let parsed = try SignedAppcast.verifyAndParse(signed, publicKeyBase64: pubB64)
        let intel14 = UpdateHostEnvironment(installedBuild: "83", osVersion: "14.0.0", isARM64: false, sparkleExecutableSize: 12345)
        let best = try #require(parsed.bestEligibleUpdate(for: intel14))
        #expect(best.build == "85")
        #expect(best.bestPayload(for: intel14)?.kind == .delta)
        // macOS 15 build 90 and arm64-only build 86 must NOT trigger false supersession on Intel macOS 14.0.0.
        #expect(parsed.supersedes(stagedBuild: "85", for: intel14) == nil)

        // Mismatched Sparkle executable size falls back to full archive.
        let modifiedSize = UpdateHostEnvironment(installedBuild: "83", osVersion: "14.0.0", isARM64: false, sparkleExecutableSize: 99999)
        #expect(best.bestPayload(for: modifiedSize)?.kind == .full)

        // Blacklisted build is skipped cleanly.
        let arm14 = UpdateHostEnvironment(installedBuild: "83", osVersion: "14.0.0", isARM64: true)
        #expect(parsed.bestEligibleUpdate(for: arm14)?.build == "86")
        #expect(parsed.bestEligibleUpdate(for: arm14, blacklistedBuilds: ["86"])?.build == "85")

        // Fail closed on 1-bit tamper or trailing bytes.
        var tampered = signed
        tampered[12] ^= 0x01
        #expect(throws: SignedAppcast.ParseError.self) { _ = try SignedAppcast.verifyAndParse(tampered, publicKeyBase64: pubB64) }
        var trailing = signed
        trailing.append(Data("<!-- extra -->".utf8))
        #expect(throws: SignedAppcast.ParseError.self) { _ = try SignedAppcast.verifyAndParse(trailing, publicKeyBase64: pubB64) }
        #else
        // Signature verification itself still runs on Linux without FoundationXML.
        let verified = try SparkleSignature.verifyAppcast(signed, publicKeyBase64: pubB64)
        #expect(!verified.isEmpty)
        var tampered = signed
        tampered[12] ^= 0x01
        #expect(throws: SparkleSignature.Failure.self) { _ = try SparkleSignature.verifyAppcast(tampered, publicKeyBase64: pubB64) }
        #endif
    }

    @Test func deferralBoundSurvivesDrainTimeoutsAdminAuthEscalatesAndRecoveryFailureUnwinds() {
        var fsm = UpdaterFSM(installedBuild: "80")
        let item = makeItem(build: "81")
        let art = makeArtifact(for: item, payload: item.deltas[0])

        _ = fsm.handle(.checkRequested(userInitiated: false), now: 0)
        _ = fsm.handle(.feedFound(generation: fsm.generation, item: item, payload: item.deltas[0], cachedArtifact: art), now: 10)

        // 1. Drain timeout at T=10000 MUST preserve original deferStartAt=10 (no starvation!).
        _ = fsm.handle(.quietTick(quiescent: true, automaticallyUpdates: true), now: 10_000)
        let reverted = fsm.handle(.handoffDrainTimedOut(generation: fsm.generation), now: 10_005)
        #expect(reverted == [.revertHandoffBarrier])
        #expect(!fsm.keepAwakeHandingOff && !fsm.quiescenceCommitted)
        if case .stagedQuietWait(_, let timing) = fsm.phase {
            #expect(timing.deferStartAt == 10)
        } else {
            Issue.record("Expected stagedQuietWait preserving timing")
        }

        // At T = 10 + 4h, deferral expires cleanly even though drain timed out earlier.
        let escalated = fsm.handle(.quietTick(quiescent: false, automaticallyUpdates: true), now: 10 + UpdatePolicy.deferralBoundSeconds)
        #expect(escalated == [.presentQuitAndRefreshHUD(artifact: art)])
        if case .promptingQuitRefresh = fsm.phase {} else { Issue.record("Expected promptingQuitRefresh") }

        // 2. Snooze holds admin prompt for 4h, then needsAdminAuthorization escalates straight to prompt WITHOUT entering handoff.
        _ = fsm.handle(.userClickedLater, now: 20_000)
        #expect(fsm.handle(.quietTick(quiescent: true, automaticallyUpdates: true, needsAdminAuthorization: true), now: 20_010).isEmpty)
        let adminEscalate = fsm.handle(.quietTick(quiescent: true, automaticallyUpdates: true, needsAdminAuthorization: true), now: 20_000 + UpdatePolicy.snoozeSeconds)
        #expect(adminEscalate == [.presentQuitAndRefreshHUD(artifact: art)])
        #expect(!fsm.keepAwakeHandingOff && !fsm.quiescenceCommitted)

        // 3. User-initiated apply failures return to the actionable prompt HUD instead of vanishing silently.
        _ = fsm.handle(.userClickedQuitAndRefresh, now: 20_020)
        _ = fsm.handle(.handoffReady(generation: fsm.generation), now: 20_021)
        let firstFail = fsm.handle(.sparkleApplyFailed(generation: fsm.generation), now: 20_022)
        #expect(firstFail.contains(.presentQuitAndRefreshHUD(artifact: art)))
        if case .promptingQuitRefresh = fsm.phase {} else { Issue.record("Expected promptingQuitRefresh after user Sparkle failure") }
        _ = fsm.handle(.userClickedQuitAndRefresh, now: 20_100)
        _ = fsm.handle(.handoffReady(generation: fsm.generation), now: 20_101)
        let escalatedRec = fsm.handle(.sparkleApplyFailed(generation: fsm.generation), now: 20_102)
        #expect(escalatedRec.contains { if case .executeRecoveryApply = $0 { true } else { false } })
        if case .applyingRecovery = fsm.phase {} else { Issue.record("Expected applyingRecovery") }

        let unwound = fsm.handle(.recoveryApplyFailed(generation: fsm.generation), now: 20_105)
        #expect(unwound == [.presentQuitAndRefreshHUD(artifact: art), .revertHandoffBarrier, .clearHealthSentinel])
        #expect(!fsm.keepAwakeHandingOff && !fsm.quiescenceCommitted && fsm.relaunchCount == 0)
        #expect(fsm.applyFailures == 1 && fsm.consecutiveNetworkFailures == 0)
        if case .promptingQuitRefresh = fsm.phase {} else { Issue.record("Expected promptingQuitRefresh after user recoveryApplyFailed") }

        // Silent recovery failure unwinds back to stagedQuietWait with retry backoff (without touching network failures).
        _ = fsm.handle(.userClickedLater, now: 20_106)
        _ = fsm.handle(.quietTick(quiescent: true, automaticallyUpdates: true), now: 20_200)
        _ = fsm.handle(.handoffReady(generation: fsm.generation), now: 20_201)
        let silentUnwound = fsm.handle(.recoveryApplyFailed(generation: fsm.generation), now: 20_202)
        #expect(silentUnwound == [.dismissQuitAndRefreshHUD, .revertHandoffBarrier, .clearHealthSentinel])
        #expect(fsm.applyFailures == 2 && fsm.consecutiveNetworkFailures == 0)
        if case .stagedQuietWait = fsm.phase {} else { Issue.record("Expected stagedQuietWait after silent recoveryApplyFailed") }

        // Quiet tick during retry backoff MUST NOT immediately re-enter handoff.
        let duringBackoff = fsm.handle(.quietTick(quiescent: true, automaticallyUpdates: true), now: 20_210)
        #expect(duringBackoff.isEmpty)
        if case .stagedQuietWait = fsm.phase {} else { Issue.record("Expected backoff to hold stagedQuietWait") }
    }

    @Test func directTargetConvergenceMutualExclusionAndUnifiedRollbackThreshold() {
        var fsm = UpdaterFSM(installedBuild: "80")
        let item81 = makeItem(build: "81")
        let item83 = makeItem(build: "83")
        let art81 = makeArtifact(for: item81, payload: item81.deltas[0])
        let art83 = makeArtifact(for: item83, payload: item83.deltas[0])

        _ = fsm.handle(.checkRequested(userInitiated: false), now: 0)
        _ = fsm.handle(.feedFound(generation: fsm.generation, item: item81, payload: item81.deltas[0], cachedArtifact: art81), now: 1)

        // Build 83 supersedes staged 81 -> evicts 81 and downloads direct 80->83 delta (zero double-hop).
        let evicted = fsm.handle(.feedSuperseded(item: item83, payload: item83.deltas[0]), now: 50)
        #expect(evicted == [.evictStagedArtifact(build: "81"), .downloadPayload(generation: fsm.generation, item: item83, payload: item83.deltas[0])])
        _ = fsm.handle(.downloadCompleted(generation: fsm.generation, artifact: art83), now: 60)

        // Concurrent silent, user, and quit triggers execute handoff at most once.
        let first = fsm.handle(.quietTick(quiescent: true, automaticallyUpdates: true), now: 70)
        #expect(first.contains { if case .beginHandoffBarrier = $0 { true } else { false } })
        #expect(fsm.handle(.userClickedQuitAndRefresh, now: 71).isEmpty)
        #expect(fsm.handle(.appWillTerminate, now: 72).isEmpty)
        _ = fsm.handle(.handoffReady(generation: fsm.generation), now: 73)
        #expect(fsm.relaunchCount == 1)
        #expect(fsm.handle(.handoffReady(generation: fsm.generation), now: 74).isEmpty)

        // Swap -> VerifyingHealth -> 2 crashes -> RollingBack -> Blacklisted.
        _ = fsm.handle(.swapAndRelaunchDispatched(generation: fsm.generation), now: 75)
        #expect(fsm.installedBuild == "83")
        _ = fsm.handle(.startupCrashObserved, now: 80)
        if case .verifyingHealth(let s1) = fsm.phase { #expect(s1.launchCount == 1) } else { Issue.record("Expected verifyingHealth") }
        let rbEffects = fsm.handle(.startupCrashObserved, now: 85)
        #expect(rbEffects.contains { if case .executeAtomicRollback = $0 { true } else { false } })
        _ = fsm.handle(.rollbackCompleted(restoredBuild: "80", blacklistedBuild: "83"), now: 90)
        #expect(fsm.installedBuild == "80" && fsm.blacklistedBuilds.contains("83") && fsm.phase == .idle)
    }

    @Test func randomizedFaultInjectionPreservesSafetyInvariantsAcross5000Steps() {
        var rng = SeededRNG(state: 0x51DE_A002)
        var fsm = UpdaterFSM(installedBuild: "80")
        var now: Double = 0
        let builds = ["81", "82", "83"]

        for _ in 0..<5_000 {
            now += Double(rng.int(in: 1..<1800))
            let b = builds[rng.int(in: 0..<builds.count)]
            let item = makeItem(build: b, critical: rng.bool())
            let payload = rng.bool() ? item.deltas[0] : (item.enclosure ?? item.deltas[0])
            let art = makeArtifact(for: item, payload: payload)
            let staleGen = fsm.generation > 0 && rng.bool() ? fsm.generation - 1 : fsm.generation

            let event: UpdaterFSM.Event
            switch rng.int(in: 0..<20) {
            case 0: event = .bundleNotWritable
            case 1: event = .relocationSucceeded
            case 2: event = .checkRequested(userInitiated: rng.bool())
            case 3: event = .feedNotModified(generation: staleGen)
            case 4: event = .feedSignatureInvalid(generation: staleGen)
            case 5: event = .feedNetworkFailed(generation: staleGen)
            case 6: event = .feedFound(generation: staleGen, item: item, payload: payload, cachedArtifact: rng.bool() ? art : nil)
            case 7: event = .downloadCompleted(generation: staleGen, artifact: art)
            case 8: event = .downloadFailed(generation: staleGen, fallbackFullPayload: item.enclosure)
            case 9: event = .feedSuperseded(item: item, payload: payload)
            case 10: event = .quietTick(quiescent: rng.bool(), automaticallyUpdates: rng.bool(), needsAdminAuthorization: rng.bool())
            case 11: event = .userClickedQuitAndRefresh
            case 12: event = .userClickedLater
            case 13: event = .appWillTerminate
            case 14: event = .handoffReady(generation: staleGen)
            case 15: event = .handoffDrainTimedOut(generation: staleGen)
            case 16: event = .sparkleApplyFailed(generation: staleGen)
            case 17: event = .recoveryApplyFailed(generation: staleGen)
            case 18: event = .swapAndRelaunchDispatched(generation: staleGen)
            default:
                if case .verifyingHealth = fsm.phase {
                    event = rng.bool() ? .healthCheckPassed : .startupCrashObserved
                } else if case .rollingBack(let sentinel) = fsm.phase {
                    event = .rollbackCompleted(restoredBuild: sentinel.lkgBuild, blacklistedBuild: sentinel.targetBuild)
                } else {
                    event = .abruptCrashReset(persistedSentinel: nil)
                }
            }

            _ = fsm.handle(event, now: now)

            #expect(fsm.relaunchCount <= 1)
            switch fsm.phase {
            case .quiescingHandoff, .applyingSparkle, .applyingRecovery:
                #expect(fsm.quiescenceCommitted)
            default:
                #expect(!fsm.keepAwakeHandingOff)
                #expect(!fsm.quiescenceCommitted)
            }
            if case .rollingBack(let sentinel) = fsm.phase {
                #expect(!sentinel.lkgBuild.isEmpty && sentinel.lkgBuild != sentinel.targetBuild)
            }
        }
    }

    @Test func laterSnoozesCriticalAndAdminPromptsForFourHoursAndAdminStaysOnSparkle() throws {
        var fsm = UpdaterFSM(installedBuild: "80", appWritable: true)
        let criticalItem = makeItem(build: "81", critical: true)
        let payload = try #require(criticalItem.enclosure)
        let art = makeArtifact(for: criticalItem, payload: payload)

        _ = fsm.handle(.checkRequested(userInitiated: false), now: 0)
        _ = fsm.handle(.feedFound(generation: fsm.generation, item: criticalItem, payload: payload, cachedArtifact: art), now: 1)

        // Critical update escalates after 15m; clicking Later snoozes for the full 4 hours.
        let esc = fsm.handle(.quietTick(quiescent: false, automaticallyUpdates: true, needsAdminAuthorization: false), now: 1 + UpdatePolicy.criticalDeferralBoundSeconds)
        #expect(esc == [.presentQuitAndRefreshHUD(artifact: art)])
        let dismiss = fsm.handle(.userClickedLater, now: 1000)
        #expect(dismiss == [.dismissQuitAndRefreshHUD])
        #expect(fsm.handle(.quietTick(quiescent: false, automaticallyUpdates: true, needsAdminAuthorization: false), now: 1000 + UpdatePolicy.criticalDeferralBoundSeconds).isEmpty)
        #expect(fsm.handle(.quietTick(quiescent: false, automaticallyUpdates: true, needsAdminAuthorization: true), now: 1000 + 60).isEmpty)
        let afterSnooze = fsm.handle(.quietTick(quiescent: false, automaticallyUpdates: true, needsAdminAuthorization: true), now: 1000 + UpdatePolicy.snoozeSeconds)
        #expect(afterSnooze == [.presentQuitAndRefreshHUD(artifact: art)])

        // Admin-required failures never route to unprivileged SideARecovery.
        for attempt in 1...3 {
            _ = fsm.handle(.userClickedQuitAndRefresh, now: 20_000 + Double(attempt * 1000))
            let readyEffects = fsm.handle(.handoffReady(generation: fsm.generation, needsAdminAuthorization: true), now: 20_001 + Double(attempt * 1000))
            #expect(readyEffects.contains { if case .executeSparkleApply = $0 { return true }; return false })
            let failEffects = fsm.handle(.sparkleApplyFailed(generation: fsm.generation, needsAdminAuthorization: true), now: 20_002 + Double(attempt * 1000))
            #expect(!failEffects.contains { if case .executeRecoveryApply = $0 { return true }; return false })
        }
    }

    @Test func cleanEarlyQuitNeverCountsTowardCrashRollback() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sa-health-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UpdateHealthStore(root: dir)
        try store.saveSentinel(UpdateHealthSentinel(targetBuild: "84", targetVersion: "0.5.76", lkgBuild: "83", lkgVersion: "0.5.75", launchCount: 0, updatedAt: 1))

        for _ in 0..<4 {
            if case .monitoring(let s) = store.recordStartup(installedBuild: "84") {
                #expect(s.launchCount == 1)
            } else {
                Issue.record("Clean early quits must stay in monitoring, never trigger rollback")
            }
            store.markCleanExit(installedBuild: "84")
            #expect(store.loadSentinel()?.launchCount == 0)
            #expect(store.loadSentinel()?.cleanExit == true)
        }
    }

    @Test func launchRollbackEntersRollingBackAndRecoversOnFailure() {
        let sentinel = UpdateHealthSentinel(
            targetBuild: "84",
            targetVersion: "0.5.76",
            lkgBuild: "83",
            lkgVersion: "0.5.75",
            launchCount: 2,
            updatedAt: 10
        )
        var fsm = UpdaterFSM(
            installedBuild: "84",
            installedVersion: "0.5.76",
            pendingSentinel: sentinel,
            rollbackRequired: true
        )
        #expect(fsm.phase == .rollingBack(sentinel: sentinel))
        #expect(!fsm.isCheckDue(now: 100))

        // If SideARecovery --rollback fails at launch, rollbackCompleted must return to .idle and emit cleanup effects.
        let effects = fsm.handle(.rollbackCompleted(restoredBuild: "84", blacklistedBuild: "84"), now: 120)
        #expect(effects == [.recordBlacklistedBuild("84"), .clearHealthSentinel])
        #expect(fsm.phase == .idle)
        #expect(fsm.installedVersion == "0.5.76")
        #expect(fsm.blacklistedBuilds.contains("84"))
        #expect(fsm.rolledBackFrom == "84")
        #expect(fsm.isCheckDue(now: 121))

        // Successful rollback restores both installedBuild and installedVersion from the sentinel's LKG fields.
        var restored = UpdaterFSM(
            installedBuild: "84",
            installedVersion: "0.5.76",
            pendingSentinel: sentinel,
            rollbackRequired: true
        )
        _ = restored.handle(.rollbackCompleted(restoredBuild: "83", blacklistedBuild: "84"), now: 125)
        #expect(restored.installedBuild == "83" && restored.installedVersion == "0.5.75")
    }

    @Test func quitDuringSilentHandoffDoesNotEnterAppQuitAndSentinelRecordsShortVersion() throws {
        var fsm = UpdaterFSM(installedBuild: "83", installedVersion: "0.5.75")
        let item = makeItem(build: "84")
        let payload = try #require(item.enclosure)
        let art = makeArtifact(for: item, payload: payload)

        _ = fsm.handle(.checkRequested(userInitiated: false), now: 0)
        _ = fsm.handle(.feedFound(generation: fsm.generation, item: item, payload: payload, cachedArtifact: art), now: 1)
        _ = fsm.handle(.quietTick(quiescent: true, automaticallyUpdates: true), now: 10)
        if case .quiescingHandoff(_, trigger: .silent, _) = fsm.phase {} else {
            Issue.record("Expected silent quiescingHandoff")
        }

        // appWillTerminate while silent handoff is active leaves trigger == .silent so quit-time recovery must bail.
        #expect(fsm.handle(.appWillTerminate, now: 11).isEmpty)
        if case .quiescingHandoff(_, trigger: .silent, _) = fsm.phase {} else {
            Issue.record("Silent handoff trigger must not become .appQuit")
        }

        let effects = fsm.handle(.handoffReady(generation: fsm.generation), now: 12)
        let persisted = effects.compactMap { effect -> UpdateHealthSentinel? in
            if case .persistHealthSentinel(let s) = effect { return s }
            return nil
        }.first
        #expect(persisted?.lkgBuild == "83")
        #expect(persisted?.lkgVersion == "0.5.75")
    }
}
