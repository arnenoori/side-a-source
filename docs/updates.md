# Signed updates

Side A uses Sparkle 2.9.6 (exact SPM version, artifact checksum pinned upstream and in `Package.resolved`) together with a single-source-of-truth updater finite-state machine (`UpdaterFSM` in `SideACore`, driven by `Updates` in `SideA`) and an isolated recovery helper (`Contents/Helpers/SideARecovery`).

The app checks `https://getsidea.com/appcast.xml` conditionally with `If-None-Match` (`ETag` / `304 Not Modified`), verifies the feed's embedded Ed25519 signature via CryptoKit against `SUPublicEDKey` before parsing, and verifies every downloaded `.delta` or `.tar.xz` payload's Ed25519 signature and exact length before promoting it into the content-addressed cache (`~/Library/Application Support/SideA/updates/cache/<sha256>`). Sparkle's optional system-profile submission is disabled.

## Automatic updates & Quit & Refresh

`Updates` owns scheduling, feed verification, and resumable HTTP `Range` staging, while disabling Sparkle's competing background scheduler (`automaticallyChecksForUpdates = false`, `automaticallyDownloadsUpdates = false`) and never holding `immediateInstallationBlock`. This eliminates stalled Sparkle sessions, `SUSkippedVersion` poisoning, unsigned XML polling, and double-hop installs: if a newer eligible build ships while a staged build waits, the older payload is evicted immediately and Side A fetches the direct delta from the installed build to the latest build.

**Silent apply (default).** Settings › General › Updates has **Update automatically** (on by default). Once a verified update is staged in `stagedQuietWait`, Side A checks `QuietInstall.hold` once a minute (and immediately on screen sleep):

- nobody is at the Mac: no keyboard or pointer input for 10 minutes, or the screen is locked (`UserPresence`);
- nothing waits in the island: no permission request, question, plan, or active reply field (`Island.pending`, `Island.replying`);
- the pool has no request in flight (`PoolProxy.inFlight == 0`);
- nothing a relaunch would disrupt is under way (`AccountStore.relaunchActivity`): sign-in, adoption, login renewal, mutating bridge command, Test Pool, unsent attachment, phone pairing, active Remote voice call (`remote.calls.onCall`), active Screen Share (`remote.screen.watcher`), or Keep Awake helper removal. Persisted text drafts (`runtime/session-drafts.json`) survive restarts and do not block updates.

When quiescence holds, Side A enters `quiescingHandoff` (mutual exclusion across silent apply, user clicks, and quit-time install): `PoolProxy.beginDrain()` stops accepting new connections and waits up to 5 seconds for active streams (aborting cleanly if a silent drain times out), Side A snapshots an APFS zero-copy last-known-good bundle into `updates/lkg/Side A.app`, writes `updates/health-sentinel.json` and `runtime/relaunching.json`, notifies Remote and Keep Awake (`handOff()`, reverted via `cancelHandOff()` on any pre-termination failure), and invokes Sparkle against a token-authenticated `127.0.0.1:0` loopback server serving the verbatim signed appcast and cached bytes (zero re-download).

**Bounded deferral -> Quit & Refresh.** If continuous user presence or active workloads prevent silent restart for **4 hours** (15 minutes for critical security updates), Side A deterministically presents a non-blocking, Apple-native floating **Quit & Refresh** HUD (`UpdatePromptPanel`, honoring Reduce Motion, keyboard shortcuts `↩`/`⎋`, and VoiceOver) instead of starving silently or popping a blocking `NSAlert`. Clicking **Later** snoozes the HUD for 4 hours while keeping silent apply armed.

**Self-healing & rollback.** If Sparkle XPC helpers wedge or fail twice, `Updates` resets Sparkle's cache and escalates automatically to `Contents/Helpers/SideARecovery` (independently verifying Ed25519 + Developer ID Team `NV46KL65S9` via `SecStaticCodeCheckValidity`). After relaunch, `Updates` monitors startup health for 10 seconds; two startup crashes without reaching healthy steady state trigger an automatic atomic APFS rollback to `updates/lkg/Side A.app` and blacklist the broken build until a newer build ships. Running from a disk image or App Translocation offers a non-blocking **Move & Reopen** relocation flow (24-hour snooze, never permanently suppressed) that strips `com.apple.quarantine` and verifies the copied bundle before launching.

**After the relaunch.** For 24 hours the menu shows "Updated to X.Y.Z", linking to that version's GitHub release. What survives the relaunch:

- hosted sessions run in Side A's tmux server (`tmux -L sidea`), adopted automatically by `HostedSessions`;
- `SideAPool` takes port 47317 once Side A's claim file goes on `willTerminate`, serves with the last plan, hands the port back on launch, and restarts itself when `CFBundleVersion` or executable mtime changes;
- Remote sends `goodbye("update")` so phones reconnect quietly; Keep Awake holds lid-sleep across the handover window.

## Local release

`./scripts/local-ci.sh` runs every gate on the Mac and builds both architectures. Releases go through `scripts/ship.sh`, which dispatches `.github/workflows/local-release.yml` on the ephemeral `side-a-release` runner.

1. Increment both `CFBundleVersion` and `CFBundleShortVersionString` in `scripts/Info.plist`, add `releases/vVERSION.md`, and rename `## Unreleased` in `CHANGELOG.md`.
2. Build with `scripts/build-app.sh release arm64` and `scripts/build-app.sh release x86_64`, then combine with `scripts/assemble-universal.sh` (universal `SideA`, `SideAKeepAwake`, `SideAPool`, `SideARecovery`, `tmux`, and `Sparkle.framework`).
3. Sign and notarize with `scripts/notarize-app.sh` (under `umask 022` in `scripts/sign-release.sh` so `Contents/CodeResources` and release archives stay world-readable). Produces stapled `.zip`, `.tar.xz` (primary updater enclosure), and custom `.dmg` (fresh website install) plus `SHA256SUMS.txt`.
4. Run `scripts/build-appcast.sh`. It hydrates up to 10 prior signed release archives and the live `appcast.xml` into `.build/appcast-history/`, runs `generate_appcast --maximum-deltas 10 --maximum-versions 5 --delta-compression lzma --embed-release-notes`, signs and verifies all `.delta` patches and the multi-version `dist/appcast.xml`, updates `SHA256SUMS.txt`, and runs `scripts/verify-appcast.py`.
5. Run `scripts/publish-release.sh vVERSION` (uploads `.dmg`, `.zip`, `.tar.xz`, all `*.delta`, and `SHA256SUMS.txt`), then `python3 scripts/publish-appcast.py` (verifies every primary and delta enclosure against live GitHub assets before atomically updating `appcast.xml`).

Official reference: https://sparkle-project.org/documentation/
