# PRD: First-Class Antigravity (`agy`) Support in Side A

Status: Validated with Codex cross-reference — Ready for implementation  
Depends on: `docs/providers/generic-providers-prd.md` (Provider Registry & ACP Runtime)  
Reference: [`pingdotgg/t3code`](https://github.com/pingdotgg/t3code) (`AntigravityAdapterV2`, `AntigravityDriver`, `AntigravityAuth`, `antigravityUsageLimits`, `antigravityUsageReader`) + verified `agy 1.5.24` CLI

## 1. Problem & Goal

Google Antigravity (`agy` CLI + Antigravity App) is a primary coding agent with:
- Structured **5-hour and weekly quota limits** per model group (`Gemini Models` vs `Claude and GPT models`) via `agy usage --json` (`v1.5.22+`).
- An **ACP stdio server** (`agy acp`: open model access from `v1.5.1+`, mid-turn prompt steering from `v1.5.0+`).
- Its own **hooks config** (`~/.gemini/config/hooks.json`) and **CLI** (`agy --resume`, `--model`, `--effort`, `--mode`, `--dangerously-skip-permissions`, `-i <prompt>`).
- Profile isolation via `GEMINI_HOME`.

Goal: Make **Antigravity** a first-class agent across Side A (Protocol, Core, Python Bridge, macOS App, iOS Remote, and Linux Daemon compatibility) while keeping existing Claude Code and Codex behavior untouched.

## 2. Verified `agy 1.5.24` Surface

1. **Quota / Usage (`agy usage --json`, min `1.5.22`)**:
   - Returns `{ "status": "SUCCESS", "command": { "name": "usage", "data": { "groups": [{ "name": "Gemini Models", "buckets": [{ "id": "gemini-weekly"|"gemini-5h", "window": "weekly"|"5h", "remaining_fraction": 0.639, "reset_time": "2026-12-10T03:56:21Z" }] }, { "name": "Claude and GPT models", "buckets": [...] }] } } }`.
   - Single normalization contract (shared by Swift `AntigravityUsageParser` and Python `antigravity_bridge.parse_usage`):
     - `usedPercent = clamp((1.0 - remaining_fraction) * 100.0, 0.0, 100.0)`.
     - Epoch-0 `reset_time` (`1970-01-01T00:00:00Z`) normalizes to `resetsAt = nil` (untouched window).
     - Preserve every bucket in `windows` (with group + window label, e.g., `Gemini 5h`, `Gemini Weekly`, `Claude/GPT 5h`, `Claude/GPT Weekly`), and compute canonical `five_hour` / `seven_day` summary windows from the highest utilization across groups so `AccountUsage.fiveHour` and `AccountUsage.weekly` work everywhere.
2. **Models (`agy models`)**:
   - Tab-separated `<id>\t<Display Name>` lines (skipping leading status noise such as `Fetching available models...`).
   - Group effort suffixes (`-low`, `-medium`, `-high`, `-xhigh`, `-max`) under base model IDs into `ModelOption` (keeping exact full IDs when no effort suffix applies).
3. **ACP Server (`agy acp`)**:
   - Semver gates: `1.5.0` mid-turn prompt steering, `1.5.1` open model access, `1.5.22` usage command.
   - Default auth method: `oauth-personal` (API key / Vertex supported via instance env vars).
   - Mode mapping: `default` ↔ Ask, `accept-edits` ↔ Accept edits, `plan` ↔ Plan, `auto` ↔ Auto, `bypassPermissions` ↔ `--dangerously-skip-permissions`.
4. **Hooks (`~/.gemini/config/hooks.json`)**:
   - JSON object mapping named entries to hook arrays (`PreToolUse`, `PostToolUse`, `Stop`, etc.).
   - Side A manages only the `"side-a-island"` key, preserving all user hooks untouched and backing up malformed JSON instead of overwriting.
   - **Hook execution adapter** (resolves Blocker C):
     - Antigravity invokes `PreToolUse` with nested `toolCall.name` / `toolCall.args` (and `sessionId`/`cwd`) rather than Claude's `PermissionRequest` (`tool_name`/`tool_input`).
     - `bridge/island_hook.py` adds an Antigravity adapter (`--agent antigravity`) that normalizes Antigravity `PreToolUse` stdin into Side A's island envelope (`agent: "antigravity"`, `request: { tool_name, tool_input, session_id, cwd }`), waits for Side A's response, and emits Antigravity's decision JSON (`allow` / `deny` with reason). If Side A is not running or times out, it exits cleanly with no blocking decision so `agy` falls back to its normal interactive prompt.
     - Isolated `GEMINI_HOME` profiles write hooks inside `$GEMINI_HOME/config/hooks.json` when enabled; `Remove Side A…` removes `"side-a-island"` from `~/.gemini/config/hooks.json` cleanly.
5. **CLI & Tmux Hosting (`agy`)**:
   - Normalized provider/launcher identity is `"antigravity"`; executable name is `"agy"` (`Hosting.Agent.antigravity.executableName == "agy"`).
   - Binary search order: configured override → `~/.local/bin/agy`, `/opt/homebrew/bin/agy`, `/usr/local/bin/agy`, `PATH` (`shutil.which("agy")`).
   - Prompt encoding uses `-i <prompt>` (unlike Claude/Codex's `-- <prompt>`).
   - Fork and image attachments are explicitly refused (not supported by `agy` tmux launch in Phase 2).

## 3. Component Design

### 3.1 Protocol & Core (`Packages/SideAProtocol`, `Sources/SideACore`)

- **`AgentProvider.antigravity`**:
  - `rawValue = "antigravity"`, `title = "Antigravity"`, `cliName = "Antigravity CLI"`, `setupURL = URL(string: "https://antigravity.google/docs/getting-started")`.
  - `allCases = [.claude, .codex, .antigravity]`; `other == nil`; `others == [.claude, .codex]`.
- **`Hosting.Agent.antigravity`** (`Sources/SideACore/Hosting.swift`):
  - Adds `executableName` (`claude` → `"claude"`, `codex` → `"codex"`, `antigravity` → `"agy"`).
  - `arguments(.antigravity, mode, images:)`, `permissionArguments(.antigravity, mode:)`, `promptFlags(.antigravity, prompt:)`, `supportsFork(.antigravity) == false`, plus composer/dialog/trust/ready screen parsers for `agy` tmux panes.
- **`IslandAgent.antigravity`** (`Sources/SideACore/Island.swift`):
  - Maps Antigravity tool names (`run_command`, `write_file`, `edit_file`, `read_file`, `call_mcp_tool`, `browser_*`) into `IslandAction` and `IslandRisk`.
  - Extends sensitive agent config path protection to `.gemini` alongside `.claude` and `.codex`.
- **`Sources/SideACore/Providers/AntigravityUsage.swift`**, **`AntigravityModels.swift`**, **`AntigravityACP.swift`**:
  - Pure Swift usage parser, model/effort parser, and `AntigravityACPRuntime` built on `ACPSessionClient` with semver version gates and `GEMINI_HOME` wiring.

### 3.2 Python Bridge (`bridge/antigravity_bridge.py` + `bridge/` integration)

Stdlib-only Python 3.9+ compatible (copied into `Sources/SideA/Resources/` automatically by existing `scripts/sync-bridge.sh` — no script edit needed):
- **`bridge/antigravity_bridge.py`**: `find_agy()`, `agy_version()`, `parse_usage()`, `usage(profile_dir)`, `parse_models()`, `models(profile_dir)`, `status(profile_dir)`, `adopt()`, `login(profile_dir)`, `logout(profile_dir)`, `install_hooks(enable, gemini_home=None)`, `hooks_status(gemini_home=None)`, `list_conversations(profile_dir)`.
- **`bridge/island_hook.py`**: Antigravity `PreToolUse` / `PostToolUse` / `Stop` normalization and response translation.
- **`bridge/sidea_bridge.py`**: Allow `"antigravity"` in `provider_of`; route `usage`, `status`, `login`, `logout`, `adopt`, `island` hooks (explicitly to `~/.gemini/config/hooks.json`, never Codex's path), and `hosting antigravity-env` to `antigravity_bridge.py`.
- **`bridge/hosting.py`**: Support `antigravity` (launching `agy` executable with `-i <prompt>`).
- **`bridge/setup.py`**: Report `agy` binary + version and `~/.gemini/config/hooks.json` (`side-a-island` labeled `Side A: Notch`).

### 3.3 macOS App, iOS Remote & Linux Daemon

- **Brand Marks (`Sources/SideA/AgentMark.swift`, `AgentMarkArt+Antigravity.swift`, `apps/ios/SideARemote/Design/AgentMarks/AgentMark.swift`)**:
  - Clean monochrome/adaptive vector mark for `.antigravity` on both macOS and iOS (matching Claude/Codex frame & baseline; no colored tile; `.custom`/`.unknown` fall back to terminal glyph).
- **macOS App (`Sources/SideA/`)**:
  - Keep `.swiftlint-baseline.json` untouched by placing new code in dedicated files/extensions (`AccountStore+Providers.swift`, `AccountStore+Antigravity.swift`, `ProvidersSettings.swift`, `ProviderSecrets.swift`).
  - Fix all exhaustive `AgentProvider` switches and eliminate silent non-Codex → Claude / non-Claude → Codex fallbacks (`SessionCommands+Actions.swift`, `DependencyCheck.swift`, `SessionStore.swift`, `SessionCommands+Turns.swift`, `ReplyReceipts.swift`).
  - Accounts & Usage: add/adopt/refresh Antigravity accounts, show Antigravity section in `MenuPlayer` when Antigravity accounts exist, and never include Antigravity in Claude-only Autopilot rotation.
  - `Settings › Notch`: add **Antigravity CLI requests** toggle wired to `~/.gemini/config/hooks.json`.
  - `RemoteRoutes+Setup.swift`: include Antigravity in `/v1/options` (`installed`, `models`, `signedIn`) and emit `OptionsList.providers`.
  - Uninstall (`Remove Side A…`): remove `side-a-island` from `~/.gemini/config/hooks.json` and delete provider Keychain secrets.
- **iOS Capability Matrix (`apps/ios/`)**:
  - Older iOS builds: safely decode `"antigravity"` and `"custom"` as `.unknown` via `JSONDecoder.reader()` and display without crashing.
  - Updated iOS build: exhaustive switches updated (`AgentMark.swift`, `SettingsMenu.swift`, `NewSessionMenus.swift`, `MacTools.swift`); supports viewing Antigravity accounts/usage/sessions and starting/configuring Antigravity sessions with models & permission modes; cleanly refuses unsupported Antigravity/custom operations (move/Autopilot switch, cross-agent handoff where `.other == nil`, fork, image attachments).
- **Linux Daemon (`Daemon/`)**:
  - Replace silent Claude fallback in `SessionServices.swift` and `Moves+Logins.swift` with explicit provider handling and clean refusals for unsupported operations; verify `swift test --package-path Daemon` and `scripts/linux-check.sh`.
- **Docs**: Update `SECURITY.md`, `CHANGELOG.md`, `docs/remote/protocol.md`, `docs/architecture.md`, and `docs/ports/linux.md`.

## 4. Non-Goals (Phase 2)

- No local HTTP `PoolProxy` for Google Antigravity endpoints (uses `GEMINI_HOME` isolation and `agy` CLI/ACP).
- No third-party Python or Swift dependencies.
- No Autopilot login-swapping for Antigravity in Phase 2 (quota display + manual account selection only).

## 5. Verification Criteria

- Sanitized, version-labelled (`agy 1.5.24`) fixtures (zero real emails, home paths, or tailnet names — verified by `scripts/scan-public-source.py`).
- Python tests (`bridge/tests/test_antigravity_bridge.py` via `scripts/test-bridge.sh`): usage parsing, model parsing, `hooks.json` idempotency + user-hook preservation + malformed backup, `island_hook.py` Antigravity `PreToolUse` allow/deny/timeout adapter, `GEMINI_HOME` routing, `hosting.py` `agy` launch args.
- Swift tests (`SideAProtocolTests`, `SideACoreTests`, `SideATests`, `SideARemoteTests`, `Daemon`): usage/models parsers, ACP version gates against fake stdio agent, `Hosting.arguments`/`permissionArguments`/`promptFlags` for `.antigravity`, `IslandAgent.antigravity` + `.gemini` path risk, wire compatibility, and full `scripts/check.sh origin/main` + `scripts/linux-check.sh`.
