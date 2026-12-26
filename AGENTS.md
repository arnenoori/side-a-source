# Side A

Side A is a macOS menu-bar app that keeps several Claude Code and Codex accounts within their limits (Autopilot trades logins between sessions), answers agent permission requests from the notch ("island"), and hosts sessions in tmux. Side A Remote is its iPhone companion: it reaches the Mac over TLS (LAN, Tailscale or a relay tunnel) and gets push through a Cloudflare relay. `sidead`, a headless Linux daemon built from the same Swift core, pairs with the phone, hosts sessions under tmux, lists accounts, tunnels through the relay and ships as a tarball and `.deb`; Windows runs it in WSL 2, and a native Windows port is not started (`docs/ports/linux.md`, `docs/ports/windows.md`, plan in `docs/ports/windows-linux-prd.md`).

Many agents work in parallel git worktrees and one coordinator merges them. If another agent launched you, stay in your worktree and your area, commit on your branch, and do not push, open pull requests or release unless told to. A session the owner talks to directly is the coordinator: it pushes, merges and runs cutovers.

Area rules live in the nested `AGENTS.md` files. Each folder that has one, this one included, also has a `CLAUDE.md` that only imports it, because Claude Code does not load a nested `AGENTS.md` on its own. Edit the `AGENTS.md`, and add both when you add an area.

Read first: `docs/architecture.md`, `docs/remote/protocol.md` (wire), `SECURITY.md` (what Side A touches), `CONTRIBUTING.md`. How Claude Code and Codex hooks really behave: `docs/remote/terminal-hooks-findings.md`.

## Commands

Run everything below, and every check, lint and test, outside any command sandbox: tests start tmux and read `ps`, which a sandbox refuses.

| Part | Command |
| --- | --- |
| Mac app: build and run your checkout | `scripts/dev.sh` (debug build; puts the installed Side A back on quit) |
| Mac app: build only | `scripts/build-app.sh debug` (output in `dist`) |
| Mac app and core tests | `scripts/sync-bridge.sh && swift test` |
| Protocol package tests | `swift test --package-path Packages/SideAProtocol` |
| iOS | `cd apps/ios && xcodegen --quiet && xcodebuild test -project SideARemote.xcodeproj -scheme SideARemote -destination "id=<simulator udid>" -derivedDataPath build/check -parallel-testing-enabled NO -skipPackagePluginValidation -quiet` |
| Bridge | `scripts/test-bridge.sh` (also runs on `/usr/bin/python3` when that is 3.9, the oldest supported) |
| Relay | `cd relay && npm run typecheck && npm run lint && npm test` |
| Site | `npm --prefix site ci && npm --prefix site run lint && npm --prefix site test && npm --prefix site run build` |
| Linux (Docker) | `scripts/linux-check.sh` (`--amd64` for x86_64, `--here` on a Linux host) |
| Daemon | `swift test --package-path Daemon --disable-build-manifest-caching` (without the flag a kept build misses added and removed files) |
| Daemon end to end (Mac, Docker) | `scripts/linux-e2e.sh` |
| Script tests | `python3 -m unittest discover -s scripts/tests` |
| Lint | `scripts/lint-swift.sh`, `scripts/lint-python.sh`, `scripts/lint-scripts.sh` |
| Scan for private data | `git archive HEAD \| tar -x -C <empty dir> && python3 scripts/scan-public-source.py <empty dir>` |

## The gate

- `scripts/check.sh` runs the gates the changed files need (against `origin/main`; `--all` runs every one). The pre-push hook (`.githooks/pre-push`) runs only its linters and the scan for private data (`--lint`), so a push takes seconds; the builds and tests run when `scripts/merge-pr.sh` merges. `scripts/setup-hooks.sh` installs the hook and `dev.sh` and `check.sh` call it. Hosted builds and tests run only on manual dispatch; `pr-text.yml` checks every pull request's body (one or two lines on top, the rest inside `<details>`).
- A pass against `origin/main` (fetched first) or `--all`, on a clean tree with nothing skipped, posts a `local-check` status on the commit. `scripts/merge-pr.sh <number>` refuses a pull request without it and squash-merges. Given several numbers it checks them together on top of `main`, once, and then merges each by itself: use that when more than one is ready. Merge only that way, squash only, and never use `--no-verify` or `gh pr merge`.
- A terminal Side A launched in pool mode breaks the gate (three bridge tests fail): run `scripts/check.sh` and `scripts/merge-pr.sh` as `env -u SIDE_A_POOL -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_SECURESTORAGE_CONFIG_DIR ...`.
- Judge a gate by its exit status, never by piped output: `| tail` hides a failure.
- A skipped gate means no pass is recorded. `CONTRIBUTING.md` ("Landing a branch") has the steps from a worktree and the traps on the way.
- **A cutover takes work already merged to `main` live:** the Mac release (`scripts/ship.sh`, which also publishes the source and the site mirror), the Linux release (`scripts/ship-sidead.sh --publish`), TestFlight and App Store submissions, and the relay deploy. Run it from a clean, up-to-date `main`, never from a feature branch. It needs no separate yes from the owner (decided 2026-12-03).

## Rules the code does not show

- **Lint baseline.** `.swiftlint-baseline.json` matches violations by line text and by message. Keep baselined lines byte-identical when editing nearby, fix legacy violations when touching them, and never run `--rebaseline` to hide something you wrote.
- **Wire.** Changes are additive and optional, a capability gates new behaviour, and optional fields (including `Bool?`, where absent means something specific) are omitted, never `null`.
- **Tests.** Wait for a condition with `eventually` (`Tests/SideATests/Eventually.swift`). Use port 0, not a fixed port. Never launch or type into the real `claude` or `codex` from a test: use the fake agents in `Tests/SideATests/Fixtures/FakeAgents`, and give any Codex probe a temporary `CODEX_HOME`. Never use a real login or a paid model call.
- **Processes.** Do not kill processes, or use simulators or ports, that you did not start. Do not call Keychain APIs that change an item's access control outside tests.
- **Public source.** Use made-up names such as `you` or `alex` in code, tests and docs: `scripts/scan-public-source.py` refuses keys, home paths and tailnet names.
- **Files Side A adds to the user's** (`~/.zshrc`, `~/.claude/settings.json`, `~/.codex/hooks.json`) carry a marker, are removed by their toggle and by Remove Side A, and leave the CLI working when Side A is off (`CONTRIBUTING.md`). Update `SECURITY.md` when files touched or network requests change.
- **UI.** Apple-native look. Text only when it is actionable: no subtitles or footers that explain a feature. Honour Reduce Motion and give actions a keyboard and VoiceOver path. Try changes with `--demo`, which never writes outside its temporary folder.
- **Linux.** `Packages/SideAProtocol` (without `SideARemoteKit` and `SideASessionKit`), `Sources/SideACore` and `Daemon` must keep building on Linux. `scripts/linux-check.sh` proves it.
- **Changelog.** A change a Mac user would notice adds plain user-facing sentences under `## Unreleased` in `CHANGELOG.md`. Version and release metadata are edited only when releasing (`docs/updates.md`).
