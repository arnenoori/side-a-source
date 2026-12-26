# Repository structure and duplication

Where each thing lives, which rules are written twice, and what is planned. Counts and progress go stale, so this file has none.

One repository ships six things: the Mac app, Side A Remote (iOS), the push relay, the website, the Linux daemon
([linux.md](ports/linux.md)) and, through WSL 2, Windows ([windows.md](ports/windows.md)). Many agents work in parallel
worktrees, so the structure has two jobs beyond tidiness: an agent should find the one place a rule or a constant lives, and
two agents on different platforms should rarely touch the same file.

## Where the code is

```
Package.swift            root package: SideA (app), SideAPool, SideARecovery, SideAKeepAwake(+Core), CSideAPTY, SideACore; host-conditional manifest
Sources/SideA            SwiftUI/AppKit app, and the Remote server with its routes and stores (Sources/SideA/Remote)
Sources/SideACore        portable logic: planner, island risk, codecs, pairing, policy; builds on Linux
Packages/SideAProtocol   wire types, frozen fixtures, SideARemoteKit and SideASessionKit (Apple only)
apps/ios                 xcodegen project over Packages/SideAProtocol
Daemon                   separate package; reaches the root through the symlink Daemon/Dependencies/side-a -> ../..
bridge                   Python; copied into Sources/SideA/Resources by scripts/sync-bridge.sh
relay, site              TypeScript, own package.json each
```

`Daemon` is a separate package so SwiftNIO stays out of the Mac and iOS builds. It needs the symlink because a path
dependency's identity is its directory name, which differs in every worktree.

## Rules written twice

Change both sides together. "Cheapest source" is the smallest change that makes drift impossible or loud.

| What | Where | Cheapest source |
| --- | --- | --- |
| Request handling, device table, idempotency, pairing | `Sources/SideA/Remote` (`RemoteServer.swift`, `DeviceStore.swift`, `Pairing.swift`) and `Daemon/Sources/SideADaemonKit` (`Server`, `Devices`, `Ledger`, `PairingBroker`, `EventHub`). `PairingLink` is already shared in `Sources/SideACore/Remote`. `RequestGate` is there too, but only the daemon uses it: `RemoteServer` has its own copy of the same limits | Split `RemoteServer` into a handler and a listener protocol |
| Self-signed TLS identity | `Sources/SideACore/Remote/SelfSignedCertificate.swift`, `Daemon/Sources/SideADaemonKit/Identity.swift` | One implementation on swift-certificates |
| Relay client and tunnel | `RelayClient.swift` and `TunnelClient.swift` in `Sources/SideA/Remote`, `RelayHTTP.swift` and `RelayTunnel.swift` in the daemon | The same split |
| Account limits read-out | `bridge/sidea_bridge.py`, `Daemon/Sources/SideADaemonKit/Accounts.swift` | Shared samples both test against |
| Reset times and token counts | `Sources/SideA/MenuPlayer.swift` (`UsageBar.format`, `TokenCount.short`), `apps/ios/Shared/Formatting/Formatting.swift` | One formatting target in `Packages/SideAProtocol` |
| Claude Code's live-session registry | `Sources/SideACore/KeepAwake.swift` (stale after three hours), `bridge/sessions.py` (stuck after ten minutes), and small readers in `Sources/SideA/WaitingNotifier.swift` and `AccountStore+AccountPrompt.swift`. The thresholds differ on purpose | Shared samples both test against |
| tmux server name and launcher | `bridge/hosting.py`, `Sources/SideA/HostedSessions.swift`, `Daemon/Sources/SideADaemonKit/HostedTmux.swift` | One JSON of constants |
| Push fallback keys | `relay/src/send.ts` (`FALLBACK`), `Packages/SideAProtocol/Sources/SideAProtocol/Push.swift`, the `PUSH_` strings in `apps/ios`. A renamed key is a silent plain notification | One fixture all three load, as the relay tests already do with others |
| Tunnel frame numbers | `relay/src/tunnel.ts` (`FRAME`), `Packages/SideAProtocol/Sources/SideAProtocol/Tunnel.swift` | The same fixture |
| The relay's quiet notice and goodbye words | `relay/src/send.ts` (`MAC_QUIET`), `relay/src/tunnel.ts` (`GOODBYES`), `Push.swift` and `Tunnel.swift` in `Packages/SideAProtocol/Sources/SideAProtocol`, `apps/ios/SideARemote/App/AppDelegate+Quiet.swift` | The same fixture |
| Secret patterns for redaction | `Sources/SideACore/Redact.swift`, `bridge/sidea_cli.py` (`_SECRET_PATTERNS`, which adds Side A's own keys). A pattern on one side only lets a secret through on the other | Shared samples both test against |
| The "Weekly " in a limit's name | Added in `Sources/SideACore/Models.swift`, taken off again in `Sources/SideA` (`Settings/AccountsSettings.swift`, `MenuPlayer.swift`, `AccountStore.swift`) | A short name beside the long one |
| Pinned versions | Sparkle in `Package.swift`, `scripts/verify-bundle.py` and docs; swift-crypto in three manifests; the Swift image in `scripts/linux-check.sh`, `scripts/linux-e2e.sh`, `scripts/package-sidead.sh` and `.github/workflows/linux.yml` | A test that compares each pair |

Not duplicates: the word for a host is only in `HostNoun.swift`, and the Mac version only in `scripts/Info.plist`.
`version` in `site/package.json` means nothing.

## Planned, in this order

1. **Linux in the gate.** `scripts/check.sh` runs `scripts/linux-check.sh` when `Sources/SideACore`, `Packages/SideAProtocol`
   or `Daemon` change and Docker is there. Until then a change can break Linux and still merge.
2. **Wire constants as fixtures**, for the push keys and tunnel frames above.
3. **Platform protocols** for secrets, power, processes, terminals, the listener and notifications, one pull request each,
   with the Apple code behind them. `SleepSystem` in [architecture](architecture.md) is the pattern.
4. **Move `Sources/SideACore` under `Packages/`**, which removes the daemon's symlink. It also moves paths in
   `.swiftlint.yml`, the lint baseline, `scripts/check.sh`, `scripts/linux-check.sh` and `.vercelignore`.
5. **Split `RemoteServer`**, then put the daemon on the shared core. A route can't move until what it calls is behind a protocol.
