# PRD: Generic Model Providers, ACP Runtime & Provider Settings

Status: Validated with Codex cross-reference — Ready for implementation  
Target platforms: macOS (`SideA`), Linux (`sidead` / `SideACore`), wire (`SideAProtocol`), iOS (`SideARemote`)  
Reference inspiration: [`pingdotgg/t3code`](https://github.com/pingdotgg/t3code) (`ProviderInstanceRegistry`, `AcpSessionRuntime`, `AcpRegistry`)

## 1. Problem & Goal

Side A currently hardcodes two agent providers (`claude` and `codex`) across `AgentProvider`, `bridge/`, `Sources/SideACore/`, `Sources/SideA/`, `Daemon/`, and `apps/ios/`. Adding a new agent (Antigravity, OpenCode, Cursor, Kiro, Goose, Gemini CLI, or a custom/enterprise wrapper) requires wiring a new enum case through dozens of files and duplicating session transport, model discovery, and credential handling.

Goal:
1. **Decouple "Driver" from "Provider Instance"** so users can configure built-in drivers (`claude`, `codex`, `antigravity`), **any ACP (Agent Client Protocol) agent**, official **ACP Registry** agents (`npx`/`uvx`/installed binaries), and **multiple isolated instances of the same driver** (custom binary path, isolated profile directory, proxy/Bedrock/Vertex env vars) from **Settings › Providers**.
2. **Side A–native capabilities beyond `t3code`**:
   - **Keychain-backed environment secrets**: per-instance env vars support secret references (`secretRef`) so API keys and proxy tokens never touch `providers.json` or logs in plaintext (macOS Keychain via `ProviderSecrets`; Linux daemon returns an explicit unsupported/unavailable error for keychain refs rather than silently dropping them).
   - **Generic quota display probe**: any provider instance can declare a structured quota probe (`"antigravity"` or `"generic-json"`) returning `UsageWindow`s for display in Side A's menu bar, Usage views, and Remote snapshots. **Quota display is explicitly decoupled from Autopilot account switching** (Autopilot login rotation remains Claude-only unless a driver explicitly implements switching).
   - **Live presentation restamping & additive wire descriptors**: renaming or recoloring a provider updates UI and `/v1/options` descriptors live without restarting running sessions; older iOS builds keep decoding safely via `AgentProvider.unknown`.

## 2. Architecture & Resolved Contracts

### 2.1 Core Data Model (`Sources/SideACore/Providers/`)

All core provider types live in `SideACore` (zero AppKit imports, builds cleanly on macOS and Linux):

- **`ProviderDriverKind`** (`OpenEnum` / `String`-backed):
  - Built-in kinds: `"claude"`, `"codex"`, `"antigravity"`, `"acp"`, `"acp-registry"`.
  - Unknown driver strings round-trip verbatim in JSON so newer/older builds never destroy user config.
- **`ProviderEnvVar`**:
  - `name: String` (validated `[A-Za-z_][A-Za-z0-9_]*`, max 128 chars)
  - `value: String` (must be empty when `secretRef != nil`)
  - `secretRef: String?` (opaque secret key ID; never persisted as plaintext in `providers.json`)
  - `sensitive: Bool`
- **Environment precedence & profile-variable mapping**:
  1. Inherited sanitized process environment
  2. Driver profile directory env var derived from `profileDirectory` when set: `claude` → `CLAUDE_CONFIG_DIR`, `codex` → `CODEX_HOME`, `antigravity` → `GEMINI_HOME`, custom/ACP → `SIDE_A_PROVIDER_HOME`
  3. Instance `environment` entries in declared order (resolved via `ProviderSecretResolver`), overriding earlier keys cleanly.
- **`ProviderUsageProbe`** (optional, display-only):
  - `kind: String` (`"antigravity"` or `"generic-json"`)
  - `command: String`, `args: [String]`
  - Generic JSON contract: `{ "windows": [{ "id": "...", "label": "...", "percent": 42.5, "resetsAt": 1765000000 }] }` (percent clamped `0...100`, `resetsAt` optional Unix seconds).
- **`ProviderInstance`** (`Codable, Identifiable, Equatable, Sendable`):
  - `id: String` (slug `[a-zA-Z][a-zA-Z0-9_-]{0,63}`; default built-ins use `"claude"`, `"codex"`, `"antigravity"`)
  - `driver: ProviderDriverKind`, `displayName: String`, `accentHex: String?`, `iconURL: String?`, `enabled: Bool`
  - `command: String?`, `args: [String]`, `environment: [ProviderEnvVar]`, `profileDirectory: String?`
  - `acpRegistryAgentID: String?`, `usageProbe: ProviderUsageProbe?`, `defaultModel: String?`, `extraConfig: [String: String]?`
- **`ProviderRegistryStore`** (`<root>/providers.json`, written atomically with `0600` via `PrivateFiles.writePrivate`):
  - Validates unique IDs, valid slugs, valid env var names, strict HTTPS allowlist on `iconURL` (`https://cdn.agentclientprotocol.com/...`), and rejects non-empty `value` when `secretRef != nil`.
  - `runtimeEquals(_:)` compares runtime fields (`driver`, `enabled`, `command`, `args`, `environment`, `profileDirectory`, `acpRegistryAgentID`, `usageProbe`, `extraConfig`) separately from cosmetic fields (`displayName`, `accentHex`, `iconURL`, `defaultModel`).
  - Disabling or removing an instance prevents new launches immediately while leaving already-running sessions intact until they finish or are stopped by the user.
- **`ProviderSecretResolver`** protocol (in `SideACore`):
  - `func secret(for ref: String) throws -> String?` — macOS app injects Keychain-backed `ProviderSecrets`; Linux/tests inject a memory or explicit-unsupported resolver.

### 2.2 Platform-Neutral ACP Transport, Client & Session Host (`Sources/SideACore/ACP/`)

Built in pure Swift (`Foundation`, zero AppKit, Linux-compatible):

- **`ACPMessage.swift`**:
  - JSON-RPC 2.0 request/response/notification framing over newline-delimited stdio (`NDJSON`).
  - Pinned to ACP `protocolVersion: 1`. Client advertises only implemented `clientCapabilities` (empty/minimal; no unimplemented filesystem or terminal callbacks).
  - Typed payloads: `InitializeParams` / `InitializeResult` (`agentInfo`, `agentCapabilities`, `authMethods`), `AuthenticateParams`, `SessionNewParams` / `SessionNewResult`, `SessionLoadParams`, `SessionPromptParams` / `SessionPromptResult`, `SessionCancelParams`, `SessionSetModelParams`, `SessionSetModeParams`, `SessionUpdate` (`agent_message_chunk`, `agent_thought_chunk`, `tool_call`, `tool_call_update`, `plan`, `available_commands_update`, `current_mode_update`), and server→client `RequestPermissionParams` / `RequestPermissionResult`.
- **`ACPProcessTransport.swift`**:
  - Injectable `ACPTransport` protocol + default `ProcessACPTransport` implementation (and pluggable process-launcher factory so `Daemon` on Linux can apply its own fd-closure and signal policy from `Daemon/Sources/SideADaemonKit/Processes.swift`).
  - Concurrent NDJSON line reading, thread-safe stdin writing, bounded stderr ring buffer (never logs secret values), JSON-RPC ID correlation, clean cancellation, and child process termination on close.
- **`ACPSessionClient.swift`**:
  - Actor owning one ACP subprocess connection: `initialize()`, `authenticate(methodId:)`, `probe()` (handshake + immediate clean shutdown for Settings **Test**), `newSession(cwd:mcpServers:)`, `loadSession(id:cwd:)`, `prompt(sessionId:text:)`, `cancel(sessionId:)`, `setModel(...)`, `setMode(...)`, and an `AsyncStream<ACPEvent>` including permission requests with reply callbacks.
- **`ACPSessionHost.swift`**:
  - Actor owning live ACP sessions for the application, resolving Blocker B cleanly:
    - Keying: `SessionKey("acp-\(providerID)-\(remoteSessionID)")` with durable mapping to `(providerID, cwd, remoteSessionID)`.
    - Transcript adapter: appends streaming assistant/thought/tool/user items into normalized `[ACPTranscriptItem]` readable by the Mac app and Remote routes without going through Python bridge files.
    - Approval routing: bridges `ACPEvent.permissionRequest` into Side A's approval queue with explicit timeout/cancel behavior and clean resolution back to `RequestPermissionResult`.
    - Disconnect/exit recovery: transitions live session state to `ended`/`failed` with captured stderr summary and rejects pending permission/prompt continuations cleanly.
    - Capability-derived abilities: emits `.reply`, `.cancel`, and `.settingsModel`/`.settingsEffort` only when supported; never advertises tmux-only abilities (`.terminal`, `.fork`).
    - **Explicit ACP vs tmux routing**:
      - Default `claude` and `codex` instances stay on their existing tmux/bridge path untouched.
      - Built-in `antigravity` supports both tmux hosting (`agy` CLI) and ACP (`AntigravityACPRuntime`).
      - Custom `acp` / `acp-registry` instances always run through `ACPSessionHost` and explicitly refuse tmux-only actions (fork, raw terminal keys, attachments).

### 2.3 Official ACP Registry Client (`Sources/SideACore/ACP/ACPRegistry.swift`)

- Fetches and caches `https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json` (`#if canImport(FoundationNetworking)` on Linux) with in-memory + disk TTL cache and offline fallback.
- Strict validation:
  - `id`: `/^[a-z0-9][a-z0-9._-]*$/` (max 128 chars)
  - `icon`: strictly `https://cdn.agentclientprotocol.com/...` (HTTPS only, no port, no userinfo)
  - `distribution`: supports `npx`, `uvx`, and locally available `binary` command resolution (no shell interpolation). Uninstalled archive-only binary entries are displayed honestly as requiring a local binary path — archive download/extraction is intentionally out of scope for Phase 1.

### 2.4 Wire Protocol Evolution (`Packages/SideAProtocol`)

Strictly additive, backward compatible, zero edits to frozen `Packages/SideAProtocol/Sources/SideAProtocolFixtures/Fixtures/v1/*`:

- Add `Capability.providers` (`"providers"`).
- Update `AgentProvider`:
  - Add `case antigravity` (`"antigravity"`) and `case custom` (`"custom"`, valid in `init?(rawValue:)` for strict server decoding of custom ACP instances, excluded from built-in `allCases = [.claude, .codex, .antigravity]`).
  - Keep `case unknown` strictly reader-only (`JSONDecoder.reader()`).
  - Keep `other` for legacy 2-way callers (`claude <-> codex`, `nil` for `antigravity`/`custom`/`unknown`); add `others: [AgentProvider]` returning all other `allCases`.
- Carry optional `providerID: String?` (omitted when `nil`, defaults to `provider.rawValue` / `agent.rawValue`) on:
  - `Account` (`Sources/SideACore/Models.swift`)
  - `RemoteAccount` (`Packages/SideAProtocol/Sources/SideAProtocol/Accounts.swift`)
  - `RemoteSession`, `HostedSession`, `StartHosted` (`Packages/SideAProtocol/Sources/SideAProtocol/Sessions.swift`)
  - `AgentOptions` (`Packages/SideAProtocol/Sources/SideAProtocol/Options.swift`)
- Add `ProviderDescriptor` (`Packages/SideAProtocol/Sources/SideAProtocol/Providers.swift`) with reasoned `// swiftlint:disable:next discouraged_optional_boolean` annotations on optional `Bool` fields and initializer parameters.
- Add optional `providers: [ProviderDescriptor]?` on `OptionsList` (`GET /v1/options`, served from `Sources/SideA/Remote/RemoteRoutes+Setup.swift`). Editing provider settings bumps an options revision / emits a state update so connected clients refresh descriptors cleanly.
- Append new v1 protocol fixtures to `Packages/SideAProtocol/Sources/SideAProtocolFixtures/Fixtures/v1/MANIFEST` and register in `FixtureTests.swift` without modifying any existing fixture bytes.

### 2.5 Mac Settings UI (`Sources/SideA/Settings/ProvidersSettings.swift`)

Register `SettingsTab.providers` cleanly across:
- `Sources/SideA/Settings/SettingsPanes.swift` (`allCases`, `groups`, `title`, `symbol`, `glyphScale`, `tint`)
- `Sources/SideA/Settings/SettingsPane.swift` (pane dispatch)
- `Sources/SideA/Settings/SettingsRoute.swift` (row inventory)
- `Sources/SideA/Settings/SettingsSearch.swift` (search entries: `"providers"`, `"acp"`, `"antigravity"`, `"custom agent"`, `"env"`)
- `Tests/SideATests/SettingsSidebarTests.swift` (row and search destination coverage)

UI structure (Apple-native, actionable text only, Reduce Motion + VoiceOver):
- **Built-in Providers**: Claude Code, Codex CLI, Antigravity — brand mark, version, enabled toggle, inspect/edit sheet (binary override, profile dir, Keychain env vars).
- **Custom & ACP Providers**: user instances with accent indicator, driver badge, inline **Test** button (`ACPSessionClient.probe()`), enabled toggle, edit/remove sheet.
- **Add Provider…** sheet: **ACP Registry** search tab + **Custom ACP / CLI** tab with **Test Connection**.
- **Security (`SECURITY.md`)**: Keychain service `Side A provider secret <instanceId>:<varName>`; Registry fetch only on explicit browse; `Remove Side A…` deletes provider Keychain secrets cleanly.

## 3. Non-Goals (Phase 1)

- Do not rewrite Claude Code or Codex existing tmux/bridge/pool/Autopilot paths to ACP.
- Do not build generic Autopilot login-swapping for custom/ACP providers.
- Do not implement archive download/extraction for uninstalled ACP Registry binaries.
- Do not modify frozen fixtures in `Fixtures/v1/` or `.swiftlint-baseline.json`.
- Do not add third-party Swift or Python dependencies.

## 4. Parallel Ownership & Verification

Exclusive file ownership across 4 implementation lanes (branched from one shared contract commit):
1. **Contracts & ACP (`SideAProtocol` + `SideACore`)**: `Packages/SideAProtocol/**`, `Sources/SideACore/**` (except `Providers/Antigravity*.swift`), `Tests/SideACoreTests/**` (except `Antigravity*`), `docs/remote/protocol.md`.
2. **Antigravity Driver & Bridge**: `bridge/**`, `Sources/SideACore/Providers/Antigravity*.swift`, `Tests/SideACoreTests/Antigravity*`.
3. **macOS App & Settings**: `Sources/SideA/**` (excluding generated `.py` resources), `Tests/SideATests/**`, `SECURITY.md`, `CHANGELOG.md`, `docs/architecture.md`.
4. **iOS & Linux Daemon**: `apps/ios/**`, `Daemon/**`, `docs/ports/linux.md`.

Verification gates (run outside sandbox, detached from TTY, pool env vars unset):
- `swift test --package-path Packages/SideAProtocol` (including new fixtures, omitted-nil JSON, strict decode refusal of unknown, reader fallback).
- `swift test` (`SideACoreTests` + `SideATests`, including fake stdio ACP agent lifecycle/permission/cancel/cleanup tests and `SettingsSidebarTests`).
- `scripts/test-bridge.sh`, `scripts/lint-swift.sh`, `scripts/lint-python.sh`, `scripts/lint-scripts.sh`.
- `swift test --package-path Daemon` and `scripts/linux-check.sh`.
- `scripts/check.sh origin/main` (including iOS simulator tests and `scripts/scan-public-source.py` on sanitized fixtures).
