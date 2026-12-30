# Side A Remote protocol (v1)

The wire contract between Side A on the Mac (`RemoteServer`) and Side A Remote on the iPhone. It
fills in the API section of [the plan](../remote.md); where the two disagree, this file wins and the
plan gets a one-line pointer here.

Status: built and shipping. Where this spec and the code disagree, the code wins.

## Conventions

- **Transport.** TLS 1.3 terminated by Side A itself, on one port. The Mac's `NWListener` presents a
  self-signed P-256 identity kept in Side A's Keychain; the phone pins the SHA-256 of that key's
  SubjectPublicKeyInfo (`fp`, from the pairing QR code or confirmed by the pairing code, see
  Pairing) in a `URLSession` server-trust delegate and accepts no other key, whatever the name or
  chain says. Tailscale is only the network: no Tailscale Serve, no `ts.net` certificate, no
  MagicDNS or HTTPS-certificate requirement on the tailnet.
- **URLs.** One origin per address, `https://<host>:47800` (Side A Dev: 47900), where `<host>` is
  the Mac's Tailscale address (`100.x.y.z`), its MagicDNS name when the tailnet has one, or in LAN
  mode its LAN address or `<name>.local`. Every address serves the same thing with the same pinned
  key. REST is `https://<host>:47800/v1/…`; the two WebSockets are `wss://<host>:47800/v1/ws/events`
  and `wss://<host>:47800/v1/ws/term/{name}`, upgraded on the same connection type as REST (see
  [mac-server](mac-server.md#listeners)). There is no second port and no channel field: the path
  picks the channel.
- **JSON.** UTF-8, camelCase keys, Swift's synthesized `Codable` names. No `Date` in any wire type:
  every moment is a `Double` of seconds since 1970 in a field ending in `At` (the existing models
  already do this, e.g. `UsageWindow.resetsAt`). Optional fields are omitted, never `null`, when
  encoding; decoders accept both. `Set`-valued fields encode as arrays sorted by raw value, so
  fixtures are byte-stable. Acronyms keep Swift's spelling (`sessionID`, `requestID`, `turnID`);
  the bridge's snake_case output never reaches the wire unadapted (see Twins).
- **Tagged unions.** `ServerEvent`, `ClientMessage` and `TermControl` all use the same framing:
  `{"type": "<name>", "data": {…}}` (`data` omitted for cases without a payload). `IslandAction`
  and `RemoteAnswer` are tagged by `kind` inline.
- **Ids.** Strings. Request ids are lowercased UUIDs. Session keys are described under
  `RemoteSession`. Image ids are lowercase hex SHA-1.
- **Open enums.** Any enum that may grow is a `RawRepresentable` string struct (see `OpenEnum`
  below), so an older client keeps the unknown value instead of failing the whole decode. Closed
  enums (`AgentProvider`, `ReplyMode`) are ordinary enums. An agent the phone doesn't know comes in
  as `AgentProvider.unknown` when read with `JSONDecoder.reader()` (the phone's decoder for what a
  computer sends: events, responses, push payloads), so one session on a new agent doesn't fail the
  whole snapshot. The phone shows that row plainly ("Agent", a neutral glyph) and treats it as neither
  Claude nor Codex: no permission modes to switch to, no handoff to "the other" agent, and no hosted
  start or resume (it says to update Side A Remote). `unknown` is never parsed from a raw value, and
  every other decoder refuses an agent it doesn't know, so a Mac or `sidead` still answers a request
  naming one (`StartHosted`, `RestartRequest`, `MoveOffer`) with 400 `bad_json`, as before.
- **Size caps.** JSON request bodies ≤ 1 MiB; uploads ≤ 20 MiB; recordings for `/v1/transcribe` ≤ 4 MiB, refused from `Content-Length` before the body is read (413 `too_large`; a recording over 5 minutes is 413 `transcribe_too_long`). Any single string in a list
  response or an event is cut at 64 KiB; the object then carries `truncated: true` and a full fetch
  exists for it.
- **Headers on every call.** `Authorization: Bearer <token>` (all but `GET /v1/hello` and the
  `/v1/pair` routes), `X-SideA-Protocol: 1`, `X-SideA-Client: SideARemote/<version> (<build>; iOS <x>)`.
  Every response carries `X-SideA-Protocol` and `X-SideA-Epoch`.
- **Device token.** `"sa1_" + base64url(32 random bytes)` without padding (47 characters). The
  prefix exists so secret scanners can recognise a leaked token; clients treat the whole string as
  opaque and never parse it.

### What this defends against

Remote can't defend against a same-user agent with full filesystem access: such a process can
already replace Side A's hook scripts or impersonate the hook socket and approve its own requests
without touching Remote. Within that boundary, the protocol defends against:

- **Other devices on the tailnet and the LAN.** Every call needs a device token; tokens exist only
  after a pairing the user approved on the Mac.
- **Browsers and DNS rebinding.** `Host` must be one of the Mac's own addresses, any `Origin` or
  `Sec-Fetch-Site` header is refused, no CORS headers are ever sent.
- **A replacement listener.** A process that binds the port after Side A quits can't present the
  pinned key (it lives in Side A's Keychain), so the phone never sends it a token.
- **A lost phone that was never paired, or was revoked.** It has no token, or a token the Mac no
  longer accepts. A paired phone that is lost is handled by Unpair, and its Lock Screen can only
  approve the safe allowlist (see `AllowGate`).
- **An agent that reads the screen during pairing.** It can see the code and submit it, but it
  can't make its attempt show the same six-digit comparison code as the user's phone (see Pairing).

The Mac's side of this is in [mac-server](mac-server.md#threat-model).

## Package layout

```
Packages/SideAProtocol/
  Package.swift
  Sources/SideAProtocol/          wire types; Foundation only
    Exports.swift                 OpenEnum, Timestamp, Cursor
    Agents.swift                  AgentProvider (moved)
    Island.swift                  IslandAction, IslandQuestion, IslandRisk (moved) + Codable
    Usage.swift                   UsageWindow, ExtraUsage, AccountUsage (moved)
    Sessions.swift                RemoteSession, FinishedSession, HostedSession, RemoteProject
    Requests.swift                RemoteRequest, RemoteSuggestion, RemoteAnswer, RequestResolution
    Talk.swift                    RemoteReply, ReplyResult, InterruptResult, Upload
    Transcript.swift              TranscriptPage, TranscriptMessage, TranscriptTool, ImageRef, FileDiff
    Accounts.swift                RemoteAccount
    Pairing.swift                 Hello, Capability, PairRequest, PairPending, PairResponse, DeviceInfo,
                                  RelayInfo, PairingTranscript (the comparison code), PushRegistration
    Options.swift                 AgentOptions (models, efforts, commands per agent)
    Extras.swift                  the "Only in Side A" types (History, Handoff, MacState, Autopilot, …)
    Events.swift                  EventEnvelope, ServerEvent, ClientMessage, StateSnapshot
    Terminal.swift                TermControl, TermFrame
    Errors.swift                  APIError, ErrorCode
  Sources/SideARemoteKit/         client: HTTP, WebSockets, SyncEngine, Outbox; Foundation only
  Sources/SideAProtocolFixtures/  a loader (test support, shipped in no app)
    Fixtures/v1/…                 the fixture files, as the target's resources
  Tests/SideAProtocolTests/
  Tests/SideARemoteKitTests/
```

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SideAProtocol",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "SideAProtocol", targets: ["SideAProtocol"]),
        .library(name: "SideARemoteKit", targets: ["SideARemoteKit"]),
        .library(name: "SideAProtocolFixtures", targets: ["SideAProtocolFixtures"]),
    ],
    targets: [
        .target(name: "SideAProtocol"),
        .target(name: "SideARemoteKit", dependencies: ["SideAProtocol"]),
        .target(name: "SideAProtocolFixtures", resources: [.copy("Fixtures")]),
        .testTarget(name: "SideAProtocolTests", dependencies: ["SideAProtocol", "SideAProtocolFixtures"]),
        .testTarget(name: "SideARemoteKitTests", dependencies: ["SideARemoteKit", "SideAProtocolFixtures"]),
    ]
)
```

- No dependencies. Swift 6 language mode, so every wire type is `Sendable` and checked.
- `SideARemoteKit` builds on macOS too, so its tests run with `swift test` on the Mac and in CI
  without a simulator. It uses `URLSession` and `URLSessionWebSocketTask` only.
- The root `Package.swift` adds `.package(path: "Packages/SideAProtocol")`; `SideACore` depends on
  the `SideAProtocol` product, `SideATests` also on `SideAProtocolFixtures`. Sparkle stays out of the
  package.
- `Sources/SideACore/Exports.swift` holds one line, `@_exported import SideAProtocol`, so no file
  in `SideA` changes its imports.
- The iOS app (`apps/ios/project.yml`) depends on `SideARemoteKit` (which re-exports nothing; the
  app imports both) and SwiftTerm.

### What moves and what gets a twin

Moved types keep their names and public API; they become `Codable` where they weren't, and gain
public memberwise initializers (they had internal ones, which a test used through `@testable`).
They also gain `Hashable` where they were only `Equatable` (`IslandQuestion`, `IslandAction`,
`UsageWindow`, `ExtraUsage`, `AccountUsage` at `Models.swift:114`), because the wire containers
below are `Hashable` and synthesized conformance needs every member to be.

| Type | Now | After |
|---|---|---|
| `AgentProvider` | SideACore/Models | **moves** unchanged |
| `IslandAction` | SideACore/Island | **moves**, gains `Codable` and `headline` / `detail` (moved off `IslandRequest`, which forwards to them) |
| `IslandQuestion`, `.Option` | SideACore/Island | **move**, gain `Codable` and `answerText(picked:other:)` (the rule `IslandView.answer` uses today) |
| `IslandRisk` | SideACore/Island | **moves**, gains `Codable` as a string; `assess(_:)` stays in SideACore as an extension (the rules are Mac policy) |
| `UsageWindow`, `ExtraUsage`, `AccountUsage` | SideACore/Models | **move**; `hitting(_:at:)` and `forFable` stay in SideACore as extensions (Autopilot policy) |
| `RemoteAccount` (iCloud sync, "elsewhere") | SideACore/Models | **renamed** `SyncedAccount`, same JSON, to free the name |
| `IslandAgent` | SideACore/Island | stays; gains `var provider: AgentProvider` |
| `IslandRequest` | SideACore/Island | stays (hook decoding); twin `RemoteRequest` |
| `Island.Pending` | SideA/Island | stays; `id` is the request id on the wire (already a stable `UUID`) |
| `IslandSuggestion` | SideACore/Island | stays (raw rule JSON never leaves the Mac); twin `RemoteSuggestion` |
| `IslandAnswer` | SideACore/Island | stays (hook line); twin `RemoteAnswer`, mapped on the Mac |
| `Island.Ready` / `IslandFinish` | SideA, SideACore | stay; twin `FinishedSession` |
| `LiveSession` | SideA/SessionModels | stays (bridge decoding); twin `RemoteSession` |
| `SessionMessage`, `SessionDetail` | SideA/SessionModels | stay; twins `TranscriptMessage`, `TranscriptPage` |
| `SessionInfo` | SideA/SessionModels | stays; twin `PastSession` |
| `Account` + `AccountUsage` | SideACore | stay; twin `RemoteAccount` |

Twins are built only on the Mac, in `Sources/SideA/Remote/Wire+Builders.swift`, from the app's
own state. The phone never sees a hook payload, a Keychain slot, a pid it could act on, or a raw
permission rule.

The bridge's `show --format remote` output is a bridge DTO, not a wire type: it is snake_case,
carries `ts` instead of `at` and raw tool `input` instead of a parsed `action`. `Wire+Builders`
decodes it into `BridgeTranscriptPage` (explicit `CodingKeys`, so `session_id` becomes
`sessionID`, not `.convertFromSnakeCase`'s `sessionId`) and adapts it: `ts → at`,
`input → IslandAction` through the island's own parser, `src` dropped.

## Wire types

### Shared basics

```swift
public typealias Timestamp = Double           // seconds since 1970
public typealias SessionKey = String
public typealias RequestID = String           // lowercased UUID

/// An enum that may grow: unknown values decode and round-trip unchanged.
public protocol OpenEnum: RawRepresentable, Codable, Hashable, Sendable where RawValue == String {}
public extension OpenEnum {
    init(from decoder: Decoder) throws { self.init(rawValue: try decoder.singleValueContainer().decode(String.self))! }
    func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }
}

/// Opaque pagination cursor. Clients store and send it back; they never parse it.
public struct Cursor: Codable, Hashable, Sendable { public let raw: String }   // encodes as a bare string
```

### Provider instances

Hosts with the `providers` capability can include `OptionsList.providers` in `GET /v1/options`.
Each `ProviderDescriptor` lists the instance `id`, driver, display name (`name`), installation status and ACP
support. Accent, sign-in state, version, and support for changing model or mode or reading usage are optional.
An absent support field means the host has not reported it.

`AgentProvider` recognizes `claude`, `codex`, `antigravity`, and `custom`. The built-in list contains the
first three. Use `custom` with the instance ID for a configured ACP agent. Reader decoders preserve a row with an
unrecognized agent as `unknown`. Strict server decoders refuse unrecognized values.

`RemoteAccount`, `RemoteSession`, `HostedSession`, `StartHosted`, and `AgentOptions` carry optional `providerID`
strings that match the descriptor `id`. When absent, the built-in instance ID is the value of `provider` or `agent`.
Omit absent provider fields from JSON. Send an explicit `StartHosted.providerID` only to hosts advertising
`providers`. The start confirmation covers this field when it is present.

### Moved island types

```swift
public enum AgentProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case claude, codex
    case unknown   // made only by JSONDecoder.reader(); not in allCases; encodes "unknown", which servers refuse
}

public enum IslandRisk: Int, Sendable, Comparable, Codable {
    case low, normal, destructive
    // Encodes "low" | "normal" | "destructive". An unknown string decodes as .destructive:
    // a value the client does not understand must never make a request easier to approve.
}

public struct IslandQuestion: Sendable, Hashable, Codable {
    public struct Option: Sendable, Hashable, Codable {
        public let label: String
        public let description: String?
        public var recommended: Bool { get }      // computed, not encoded
        public var title: String { get }          // computed, not encoded
    }
    public let question: String
    public let header: String?
    public let options: [Option]
    public let multiSelect: Bool
    /// Picked labels then typed text, joined with ", ": what goes back to Claude Code.
    public func answerText(picked: [String], other: String?) -> String
}

public enum IslandAction: Sendable, Hashable, Codable {
    case command(String)
    case edit(path: String, removed: String, added: String)
    case write(path: String, content: String)
    case patch(files: [String], text: String)
    case read(path: String)
    case fetch(String)
    case search(String)
    case mcp(server: String, tool: String, arguments: String)
    case question([IslandQuestion])
    case plan(String)
    case other(tool: String, arguments: String)

    public var headline: String { get }
    public var detail: String { get }
}
```

`IslandAction` JSON is tagged by `kind`:

```json
{"kind": "command",  "command": "npm test"}
{"kind": "edit",     "path": "/x/a.swift", "removed": "…", "added": "…"}
{"kind": "write",    "path": "/x/a.swift", "content": "…"}
{"kind": "patch",    "files": ["a.swift"], "text": "*** Begin Patch…"}
{"kind": "read",     "path": "/x/a.swift"}
{"kind": "fetch",    "url": "https://…"}
{"kind": "search",   "query": "TODO in Sources"}
{"kind": "mcp",      "server": "github", "tool": "create_issue", "arguments": "{…}"}
{"kind": "question", "questions": [{"question": "…", "header": "…", "options": [{"label": "…", "description": "…"}], "multiSelect": false}]}
{"kind": "plan",     "plan": "## Plan…"}
{"kind": "other",    "tool": "NotebookRun", "arguments": "{…}"}
```

Rule for later kinds: every new kind also carries `tool` and `arguments`. A decoder that does not
know the kind decodes `.other(tool: tool ?? kind, arguments: arguments ?? "")`, so no new case is
ever needed on an old phone.

### RemoteSession

One row per live agent process, plus hosted tmux sessions that have no agent process yet.

```swift
public struct SessionStatus: OpenEnum { public let rawValue: String }
// .working ("busy" in Claude Code's registry, unless its transcript shows the turn ended with no subagent
//  still at work), .waiting, .idle ("idle", and "shell": the turn ended with background shells running),
// .finished, .starting, .exited,
// .unknown (the Mac couldn't establish the state, e.g. a Codex rollout tail with no turn marker, or a process
//  stopped from its terminal; it authorizes nothing: no Continue on phone, no interrupt, no `auto` typing)

public struct SessionFlag: Codable, Hashable, Sendable {
    public struct Kind: OpenEnum { public let rawValue: String }   // stuck, loop, failing, bloated, unsent
    public let kind: Kind
    public let text: String
}

public struct SessionAbility: OpenEnum { public let rawValue: String }
// .transcript, .followUp, .note, .interrupt, .type (hosted: free text at any time),
// .terminal, .continueOnPhone, .end, .replyTerminal (a Codex session outside Side A's panes, reached
// through Codex's shared app server: a reply shows in its terminal as the user's message),
// .replyInbox (a Claude session outside Side A's panes, idle or finished, whose inbox hook is
// waiting: a reply wakes it and Claude Code shows the model the text as a note, not as user input),
// .replyTyped (idle in a pane on the user's own tmux server, whose screen the Mac reads, with no hook
// waiting and no app server: a reply is typed there as the user's own message and submitted; never a
// Ghostty tab, whose prompt can't be seen, so the reply would go in after a draft there and with it),
// .settingsModel "settings.model", .settingsEffort "settings.effort", .settingsMode "settings.mode",
// .settingsFast "settings.fast" (POST …/settings takes that field now; Claude: model, effort and mode
// while idle, in a session Side A hosts or one in a pane on the user's own tmux server, through Claude
// Code's /model picker, /effort slider and Shift+Tab, for this session only; never fast; never a Ghostty
// tab outside tmux, whose screen can't be read), .turnDiff (GET …/turns/{turnID}/diff),
// .compact and .review (idle only; Codex thread/compact/start and review/start; Claude's compact only
// in a session Side A hosts)

public struct RemoteSession: Codable, Hashable, Sendable, Identifiable {
    public let id: SessionKey
    public var conversationID: String?        // Claude session id or Codex thread id; transcripts are keyed by it
    public var agent: AgentProvider
    public var title: String                  // the same title the Mac shows
    public var cwd: String?
    public var project: String                // SessionStore.projectName: a worktree names its main repo
    public var branch: String?
    public var worktree: Bool
    public var accountID: String?
    public var accountName: String?
    public var model: String?                 // the same as settings.model, for phones that predate settings
    public var effort: String?                // the same as settings.effort
    public var status: SessionStatus
    public var waitingFor: String?            // Claude Code's own words, e.g. "permission"
    public var statusAt: Timestamp?           // when status last changed
    public var lastReplyAt: Timestamp?        // for "date by last reply" and sorting
    public var step: String?                  // the current step line
    public var context: Int?                  // tokens
    public var contextPercent: Double?        // 0–100: Claude's statusline used_percentage, Codex last tokens / window
    public var flag: SessionFlag?
    public var cost: Double?                  // USD: Claude's statusline or transcript, Codex threadUsage.estimatedUsageUsdMicros
    public var openRequests: [RequestID]      // in arrival order
    public var mail: MailState?               // a note or stop not yet taken
    public var hosted: String?                // tmux session name when hosted
    public var abilities: Set<SessionAbility>
    public var headless: Bool                 // claude -p / SDK runs: listed, never offered Reply
    public var ports: [ListeningPort]?        // M3 (`ports`); nil from a Mac that doesn't report them
    public var memoryBytes: Int?              // M3
    public var handoffFrom: HandoffLink?      // restart.agent: the conversation the other agent handed off to this one
    public var abilityReasons: [String: String]?  // why an ability the phone shows is off, keyed by its raw value
    public var settings: SessionSettings?     // capability `settings`
    public var turnID: String?                // the running turn, else the last: what .turnDiff reads
    public var plan: TurnPlan?                // the turn's live plan list
    public var backgroundTasks: Int?          // subagents and background shells still running
    public var pullRequest: PullRequest?      // capability `sessions.pullRequest`
    public var snooze: SessionSnooze?         // capability `sessions.snooze`; left out once it wakes
    public var failure: SessionFailure?       // capability `sessions.failure`
}

public struct PullRequest: Codable, Hashable, Sendable {
    public struct State: OpenEnum { public let rawValue: String }    // open, draft, merged, closed
    public struct Checks: OpenEnum { public let rawValue: String }   // passing, failing, pending
    public let url: String                    // the link Claude Code recorded for the conversation (`pr-link`)
    public let number: Int?                   // from gh, else from the link's /pull/<n>
    public let title: String?
    public let state: State?                  // nil until gh has answered
    public let checks: Checks?                // nil with no checks, or none read
}

public struct SessionSnooze: Codable, Hashable, Sendable {
    public struct Choice: OpenEnum { public let rawValue: String }   // hour, threeHours, morning, needsMe
    public let choice: Choice
    public let until: Timestamp?              // nil for needsMe
    public let at: Timestamp
}

public struct SessionFailure: Codable, Hashable, Sendable {
    public struct Kind: OpenEnum { public let rawValue: String }
    // contextFull, folderPermission, signedOut, gitAuth, transient
    public struct Fix: OpenEnum { public let rawValue: String }      // compact, atMac, terminal, wait
    public let kind: Kind
    public let message: String                // one line a person can act on, in the Mac's words
    public let retryable: Bool                // auto-continue never tries a failure again when false
    public let fix: Fix?
    public let at: Timestamp?
    public var detail: String?                // the agent's own words, keys and tokens taken out, at most 200 characters
}

public struct PermissionMode: OpenEnum { public let rawValue: String }
// Claude: .default, .plan, .acceptEdits, .auto, .dontAsk, .bypassPermissions, the newest its transcript recorded (Claude
//   writes one at each change) or a Side A hook reported.
// Codex: from the app server's thread settings, or for one in a terminal from its rollout (the newest turn_context and
//   any thread_settings_applied since), both read alike and never as a safer mode than the thread runs in. First what
//   lets it act unasked, over plan (only instructions to the model): .dangerFullAccess (no sandbox), .never
//   (approvalPolicy never), .auto (Codex's auto-review, "Approve for me": its reviewer model answers approvals). Then
//   .plan or .default (collaborationMode) when it asks the user (on-request, untrusted, on-failure) inside a sandbox
//   that reads, or writes only the thread's folder, with no network. Anything else leaves `mode` nil: a granular or
//   missing approval policy or reviewer, an external sandbox, another writable folder, network access, a permission
//   profile of the user's own.
// `raises`: everything but .default, .plan and .acceptEdits, and any value the phone doesn't know.

public struct SessionSettings: Codable, Hashable, Sendable {   // nil fields: the Mac couldn't read them
    public let model: String?
    public let effort: Effort?
    public let mode: PermissionMode?
    public let fast: Bool?                    // Claude's fast mode; nil for Codex
}

public struct TurnPlan: Codable, Hashable, Sendable {   // Codex turn/plan/updated, Claude's newest TodoWrite
    // Codex's goes at the next turn's start; Claude's stays across turns until it's all done, then goes at the next prompt.
    public let explanation: String?
    public let steps: [TranscriptTodo]
}

public struct MailState: Codable, Hashable, Sendable {
    public struct Kind: OpenEnum { public let rawValue: String }   // note, stop
    public let kind: Kind
    public let at: Timestamp
}
```

- **`id`.** The conversation id when known; otherwise `pid-<pid>-<started>` (process start in whole
  seconds, as `LiveSession.started`), or `tmux-<name>` for a hosted session still starting. When a
  session's conversation id first appears or changes (`/clear`, resume), the server sends
  `session.remove{id: old, replacedBy: new}` then `session.upsert` for the new key. All session
  paths accept any of the three forms.
- **`abilities`** is the server's answer to "what can I do here right now", so the phone never
  re-derives Mac rules. Examples: a non-hosted Claude session that is working has `.note`,
  `.interrupt`, `.followUp` (queued); a finished one with a waiting Stop hook has `.followUp`.
  A Claude note joins the session after its own next tool call, never a subagent's; a session
  whose turn is paused on background work has no next tool call, so its Stop hook waits for the
  note (holding `runtime/mail/<pid>.waiter`) and wakes the session with it through `asyncRewake`.
  Codex sessions take notes but not stops: the Mac leaves `runtime/mail/codex/<thread id>.json`
  and the island's Codex PostToolUse hook hands it over as `additionalContext` after the next
  tool (by thread id, since a turn's hooks run in the TUI or the shared app server). That needs
  the island's Codex hooks installed and trusted in Codex, and a thread started after that (a
  thread loads its hooks when it starts; an older one leaves the note waiting, as its `mail`
  shows). Codex 0.163 fails a PreToolUse `continue: false`, so a stop is still refused.
  `.interrupt` for a Codex session outside Side A's panes needs `.replyTerminal`.
- **`abilityReasons`** names why an ability is off in plain words ("Claude is working. Try when
  it's idle.", "Codex has no fast mode."). The phone shows the control disabled with that line;
  an ability with no reason is simply not offered. A Claude session's settings say "Changing the
  model here needs the session to run in tmux or in Side A." in a Ghostty tab outside tmux, and
  "Changing settings needs a session Side A hosts." anywhere else Side A can't type.
- **`settings`** is what the session runs with now. Claude: model, `effort.level` and `fast_mode`
  from the side-a-live statusline, mode from the transcript's `permission-mode` record or the
  hooks' `permission_mode`. Codex: `ThreadSettings` (`thread/settings/updated`, `thread/read`).
  `model` and `effort` stay filled for older phones.
- The pid is not on the wire. The phone acts on sessions only through these paths.
- **`pullRequest`** (capability `sessions.pullRequest`) is the pull request Claude Code recorded for
  the conversation, only an `https://github.com/<owner>/<repo>/pull/<n>` link (no user, password or
  port); any other host is neither run through `gh` nor sent. The link goes at once; `state`, `checks`, `number` and `title` come from
  `gh pr view <url> --json number,title,state,isDraft,statusCheckRollup`, run detached at most once a
  minute per pull request (every ten minutes for a closed one, and never again for a merged one whose checks have ended) and only when `gh` is in /opt/homebrew/bin, /usr/local/bin or /usr/bin. A `gh`
  that exits 4 or asks for `gh auth login` is left alone for ten minutes; nothing waits on it and
  nothing fails for it. Checks read failing when any check run or status failed, pending while any runs.
  A read that changes what the row shows sends a `session.upsert`.
- **`snooze`** (capability `sessions.snooze`) is kept on the Mac in `remote/snoozes.json`, beside the
  pins and archive the Mac also keeps, so every phone shows the same list. It is set with
  `POST /v1/sessions/{id}/snooze` and leaves the row as soon as anything wakes it: an open request or
  `waiting`, a `failure` or a `failing` or `stuck` flag, its `until` passing, a new turn (someone sent it
  a message, from anywhere), a reply from a phone, or, for `needsMe`, the session going from working to
  idle or finished. While it sleeps, a finished turn's push and a new health flag's push are not sent;
  pushes for what wakes it go as usual. A snooze past its `until` keeps nothing quiet, even before the
  row says it woke. The wake timer is armed from the saved snoozes when Remote starts, and sends the
  rows again when it fires. A snooze whose session has been gone for a week is forgotten. A Codex session outside
  Codex's shared server has no `turnID`; there a message typed at its own terminal wakes it when the
  bridge reads a `user_message` in its rollout stamped after the snooze was set (`promptAt`, Mac-side
  only), so an old message never wakes it after a restart.
- **`failure`** (capability `sessions.failure`) names a failure the Mac recognises in the session's last
  API error reply (Claude's `isApiErrorMessage`, Codex's `error` event or a `task_complete` with an
  `error`), never a failed tool's output, cleared by a new prompt, a later reply from the agent or a
  tool result that succeeds. `folderPermission` needs a folder Files and Folders can grant named on
  the refused line. `transient` shows only once the session has
  stopped on it. `AgentFailure` in SideACore classifies; `Redact.secrets` takes keys and tokens out of
  `detail`, and out of `hosted.attention` screen lines, before they leave the Mac.

### FinishedSession

The twin of `Island.Ready`: a turn that ended with nothing left running.

```swift
public struct FinishedSession: Codable, Hashable, Sendable, Identifiable {
    public var id: SessionKey { sessionID }
    public let sessionID: SessionKey
    public let turnID: String                // Ready.id (Island.swift:31), lowercased UUID; immutable, one per finished turn
    public let title: String
    public let summary: String               // IslandFinish.summary: first line of prose, ≤ 160 chars
    public let at: Timestamp
    public let canFollowUp: Bool             // a Stop hook is waiting (or the session is hosted)
}
```

`turnID` names this finished turn and no other. A follow-up to a finished session must carry it
(`RemoteReply.turnID`); if the session has since started and finished another turn, the Mac
answers 409 `turn_changed` instead of waking the newer waiter. A reply queued from turn A's
notification can therefore never land on turn B.

Finished sessions are listed while the Mac keeps them (two hours, newest eight), whether or not
the island's Finished panel is on: with a paired device, the Remote switch keeps Stop waiters.

### RemoteRequest

The twin of `Island.Pending`.

```swift
public struct AnswerKind: OpenEnum { public let rawValue: String }
// .allow, .always, .deny, .terminal, .answers, .approvePlan,
// .allowMode (listed only: the Mac takes AnswerBody.mode with .allow; never an answer's own kind)

public struct RemoteSuggestion: Codable, Hashable, Sendable, Identifiable {
    public let id: String        // first 16 hex of SHA-256 of the suggestion's rule JSON
    public let title: String     // "Always allow Bash(npm run test:*) in this project"
    public let scope: SuggestionScope?   // .session (until the session ends) or .saved (a settings file); absent for a mode switch and from an older Mac
}
// After the agent's own suggestions the Mac lists each allow rule narrowed to the session, so a phone can offer
// "Allow for Session"; the first suggestion stays the agent's own.

public struct RemoteRequest: Codable, Hashable, Sendable, Identifiable {
    public let id: RequestID
    public let sessionID: SessionKey?
    public let agent: AgentProvider
    public let tool: String
    public let action: IslandAction
    public let headline: String              // computed on the Mac; shown when `action` is .other on an old phone
    public let detail: String
    public let reason: String?
    public let risk: IslandRisk              // presentation only: the label and colour
    public let riskReason: String?
    public let gate: AllowGate?           // what an Allow needs on the phone; decides, risk doesn't
    public var allowGate: AllowGate { get }  // computed, not encoded: gate ?? .unlock; the phone reads this, never `gate`
    public let suggestions: [RemoteSuggestion]   // empty when risk == .destructive or agent == .codex
    public let answers: Set<AnswerKind>      // which answers the Mac accepts for this request
    public let title: String                 // session title, project, or agent name, as the island shows
    public let project: String?
    public let accountName: String?
    public let headless: Bool
    public let arrivedAt: Timestamp
    public let handBackAt: Timestamp?        // Codex and headless: handed back to the terminal then
    public let truncated: Bool               // some string in `action` was cut; GET /v1/requests/{id} has it whole
    public let modes: [PermissionMode]?      // what .allowMode may switch to, best first (capability answers.mode)
    public let denyWords: ConfirmLevel?      // the key a deny with a message is signed with; absent from a Mac that takes it unsigned
    public let notes: [String]?              // what the input asks for besides what `action` shows, a line each: "Replaces every match in the file".
                                             // `detail` ends in them too ("• …"), for a phone that doesn't know them; absent when there are none
}
```

`answers` encodes the island's rules once, on the Mac: questions accept `.answers`, `.deny`,
`.terminal`; plans accept `.approvePlan`, `.deny`, `.terminal`; other requests accept `.allow`,
`.deny`, `.terminal`, and `.always` only when a suggestion exists and the risk isn't destructive.

```swift
public struct AllowGate: OpenEnum { public let rawValue: String }
// .lockScreen  Allow works from a locked phone (notification action, Live Activity button)
// .unlock      Allow needs the phone unlocked (notification action with .authenticationRequired,
//              an App Intent with .requiresAuthentication, or the app)
// .biometric   Allow only inside the app, after Face ID, with an X-SideA-Confirm signed by the
//              confirm key (Signed confirms)
// A missing gate means .unlock. An unknown value decodes as .biometric, the same rule as an
// unknown IslandRisk: a value the phone doesn't understand never makes approval easier.
```

The gate is an explicit allowlist computed on the Mac (`AllowGate.of(_:project:)` in
SideACore), not derived from `IslandRisk`, whose rules are heuristics for the label only:

| Request | Gate |
|---|---|
| `IslandRisk` destructive (any kind) | `.biometric` |
| anything with `notes`, or with hidden characters or padding | `.unlock` |
| `.read` of prose, a picture or source inside the session's project (cwd or its git root), outside hidden folders and not named for settings or secrets | `.lockScreen` |
| `.search` inside the project: a Glob, or a Grep that doesn't show matching lines and whose `glob` can't match a secret's name | `.lockScreen` |
| `.edit`, `.write`, `.patch`, `.command` (any shell), `.mcp`, `.fetch`, `.other`, any other read or search, an unknown kind | `.unlock` |
| any answer that widens permissions: `.always`, `approvePlan(acceptEdits: true)` | `.unlock` (never offered for `.biometric`) |
| `.approvePlan(acceptEdits: false)` | `.unlock` |
| `.answers` (questions) | `.unlock` |
| `.deny` with a message | no gate: `denyWords`, what a reply to the session needs (`ConfirmPolicy.session` of the mode the CLI sent with the request) |
| `.deny` without one, `.terminal` | no gate |
| `.allow` with `AnswerBody.mode` | the request's gate, and `.biometric` when the mode `raises` |

With `confirm.signed`, the Mac enforces gates by signature ([Signed confirms](#signed-confirms)):
`.biometric` needs the confirm key, `.unlock` the unlock key or the confirm key, `.lockScreen` none.
Without it, a phone's `confirmDestructive: true` is the old check (422 `needs_confirm`).
`confirmDestructive` still decodes, but a Mac with `confirm.signed` ignores it. The gate is
recomputed when the answer arrives; if it rose since the phone showed the request, the answer is
409 `gate_changed` and the phone refetches and reviews again.

### RemoteAnswer

```swift
public struct QuestionAnswer: Codable, Hashable, Sendable {
    public let question: String      // IslandQuestion.question, verbatim (it is the key Claude Code expects)
    public let picked: [String]      // option labels, verbatim, "(Recommended)" included
    public let other: String?        // typed text
}

public enum RemoteAnswer: Codable, Hashable, Sendable {
    case allow(confirmDestructive: Bool)
    case always(suggestionID: String)
    case deny(message: String?)
    case terminal
    case answers([QuestionAnswer])
    case approvePlan(acceptEdits: Bool)
}
```

JSON: `{"kind": "allow", "confirmDestructive": false}`, `{"kind": "always", "suggestionID": "…"}`,
`{"kind": "deny", "message": "…"}`, `{"kind": "terminal"}`,
`{"kind": "answers", "answers": [{"question": "…", "picked": ["…"], "other": "…"}]}`,
`{"kind": "approvePlan", "acceptEdits": true}`.

The Mac maps it to `IslandAnswer`: `.always` looks the suggestion up by id; `.answers` builds
`[question: answerText(picked:other:)]` with the request's stored input; `.approvePlan` passes the
stored input. The phone never sends tool input back. This is the only answer schema: the Mac's
`RemoteAnswers.resolve` (mac-server) implements exactly this table and these refusals.

| Answer | Becomes | Refused (422 `invalid_answer`, `details.reason`) when |
|---|---|---|
| `allow` | `.allow` | not in `answers` (`not_allowed`, e.g. a question or a plan); gate `.biometric` without `confirmDestructive: true` (`needs_confirm`); with `confirm.signed`, a missing or bad `X-SideA-Confirm` is 401 `confirm_required` / `confirm_invalid` instead, and a risen gate is 409 `gate_changed` |
| `always{suggestionID}` | `.always(suggestion)` | not in `answers` (`not_allowed`); unknown id (`unknown_suggestion`) |
| `deny{message?}` | `.deny(message)`, trimmed to 2,000 characters | never; a message (more than whitespace) with a missing or bad `X-SideA-Confirm` is 401 `confirm_required` / `confirm_invalid`, and the request stays open |
| `terminal` | `.terminal` | never |
| `answers[…]` | `.answers([question: answerText], input:)` | not a question (`not_allowed`); a `question` that isn't one of the request's, a label that isn't one of its options, or two labels on a single-select question (`unknown_option`); a question with no answer (`incomplete`); `other` over 2,000 characters (`too_long`) |
| `approvePlan{acceptEdits}` | `.approvePlan(input:, acceptEdits:)` | not a plan (`not_allowed`) |

```swift
public struct RequestResolution: Codable, Hashable, Sendable {
    public struct By: OpenEnum { public let rawValue: String }
    // .mac (island or notification), .device, .terminal (answered in the CLI), .handedBack (Codex timeout),
    // .sessionEnded, .turnFinished, .autoAnswered (the Mac answered by itself after a minute,
    // AutopilotState.answersRecommended; `answer` is .answers or .approvePlan)
    public let requestID: RequestID
    public let by: By
    public let deviceID: String?     // when by == .device
    public let deviceName: String?
    public let answer: AnswerKind?   // nil when not answered by a person or by .autoAnswered
    public let at: Timestamp
}
```

### Talk

```swift
public enum ReplyMode: String, Codable, Sendable { case auto, followUp, note, keys }

public struct Key: OpenEnum { public let rawValue: String }
// "enter", "esc", "tab", "up", "down", "left", "right", "ctrl-c", "backspace", or one printable character

public struct ReplySubmit: OpenEnum { public let rawValue: String }   // .queue (the next turn: Tab in Codex, Enter in Claude Code), .steer (into the running turn: Enter in Codex; Claude treats it as .queue)

public struct RemoteReply: Codable, Hashable, Sendable {
    public let text: String          // may be empty only in .keys mode
    public let mode: ReplyMode
    public let keys: [Key]?          // .keys mode only; hosted sessions only
    public let submit: ReplySubmit?  // hosted and replyTerminal sessions; missing means steer (Claude Code queues either way); `followUp` always queues
    public let attachments: [String] // Upload ids (Upload.id), never paths
    public let turnID: String?       // required when the session is finished: FinishedSession.turnID
    public var replaces: String?     // replies.queue: the QueuedReply.id this takes the place of
    public var seen: String?         // replies.seen: ReplyMark.marks(session, finished).first when Send was pressed
    public var promotes: String?     // replies.promote: the QueuedReply.id this sends now
    public var call: CallReply?      // call.handsFree: {callID, proposalID}, the call proposal this is, sent under that call's hands-free grant
}

public struct InterruptRequest: Codable, Hashable, Sendable {
    public struct When: OpenEnum { public let rawValue: String }   // .now, .nextStep
    public let when: When            // body optional; absent means .now
    public var send: Bool?           // Interrupt and Send: a reply follows; absent or false is a plain Stop
    public var resend: Bool?         // interrupt.resend: no reply follows; what the stop takes back goes again by itself
}

public struct ReplyResult: Codable, Hashable, Sendable {
    public struct Delivery: OpenEnum { public let rawValue: String }
    // .typed (pasted into the hosted pane, Enter sent), .followUp (handed to the waiting Stop hook),
    // .queued (delivered when the session next finishes), .note (left as mail), .inbox (left in a
    // replyInbox session's inbox; its hook takes it within a second)
    public let delivery: Delivery
    public let sessionID: SessionKey
}

public struct InterruptResult: Codable, Hashable, Sendable {
    public struct Method: OpenEnum { public let rawValue: String }
    // .escape (hosted), .stop (mail), .turnInterrupt (replyTerminal: Codex's app server interrupted the turn)
    public let method: Method
}

public struct Upload: Codable, Hashable, Sendable {
    public let id: String
    public let path: String          // where it is on the Mac, for the prompt
    public let mime: String
    public let bytes: Int
}
```

#### Delivery table

The one table for what a reply does. Mac-server and hosting implement it; the phone's composer
picks its placeholder from it. Rows are checked top to bottom; "Claude"/"Codex" only where they
differ. Every cell is a `ReplyResult.delivery` or an error.

| Session state | Hosted | `auto` | `followUp` | `note` | `keys` |
|---|---|---|---|---|---|
| has an open request (`waiting`) | either | 409 `session_waiting` | 409 `session_waiting` | Claude: `.note`; Codex: `.note` with its mail hooks on, else 409 `cannot_deliver` | hosted: sent; unhosted: 409 `not_hosted` |
| `unknown` | either | 409 `cannot_deliver` | 409 `cannot_deliver` | 409 `cannot_deliver` | hosted: sent |
| working, Codex with `replyTerminal` | no | `.typed` (steers the turn) | `.queued` (Codex's own queue) | 409 `cannot_deliver` | 409 `not_hosted` |
| idle or finished, Codex with `replyTerminal` | no | `.typed` (starts a turn) | `.typed` | 409 `cannot_deliver` | 409 `not_hosted` |
| working | yes | Claude: `.typed` (Claude Code queues a message submitted mid-turn); Codex: `.typed` (Enter, which steers the turn), or `.queued` with `submit: queue` (Tab, Codex's own queue) | Claude: `.queued`; Codex: `.queued` (typed and submitted with Tab) | Claude: `.note`; Codex: `.note` with its mail hooks on, else 409 `cannot_deliver` | sent |
| working | no | Claude: `.note`; Codex: 409 `cannot_deliver` | Claude: `.queued`; Codex: 409 `cannot_deliver` | Claude: `.note`; Codex: `.note` with its mail hooks on, else 409 `cannot_deliver` | 409 `not_hosted` |
| finished, Stop hook waiting | either | `.followUp` | `.followUp` | 409 `cannot_deliver` | hosted: sent; unhosted: 409 `not_hosted` |
| idle (or finished with no waiter), Claude with `replyInbox` | no | `.inbox` | `.inbox` | `.inbox` | 409 `not_hosted` |
| idle (or finished with no waiter) | yes | `.typed` | `.typed` | 409 `cannot_deliver` | sent |
| idle (or finished with no waiter), with `replyTyped` | no | `.typed` (typed into its own terminal tab), or 409 `cannot_deliver` when the tab shows a dialog, a draft or another program (see Continue hint) | same | 409 `cannot_deliver`, `details.hint = "continueOnPhone"` | 409 `not_hosted` |
| idle (or finished with no waiter) | no | 409 `cannot_deliver`, `details.hint = "continueOnPhone"` | same | same | 409 `not_hosted` |

- **Continue hint.** `details.hint = "continueOnPhone"` comes only when Continue on phone can take the session: the Mac
  has tmux 3.4 or later and `POST /v1/sessions/{id}/continue` wouldn't refuse it. Without tmux the refusal has no
  hint and says to install it; a session Continue would refuse gets Continue's reason. A reply typed into a session's
  own tab that fails carries the hint too, under the same condition, when a retry would meet the same thing or could
  type it twice: a draft nothing can set aside, the tab not showing the session, its pane or tab not found, text
  typed in but not sent. Its message says what went wrong. A session that is asking something or isn't ready yet gets
  no hint: a retry is the answer there.
- **Drafts.** A reply is never typed after text already in the prompt: pasted there, it would go to the agent as one
  prompt with that text. Typing into a Claude session, in Side A's panes and in the user's own tmux, a draft in the
  prompt is set aside with Claude Code's stash (Ctrl+S) and comes back once the reply is in, and the same reply left
  typed but unsent only gets its Enter. Text Ctrl+S leaves where it was is a draft the stash couldn't take (Claude Code
  ignores the key while an overlay or its history search has the keys, 2.1.333), unless the screen has no colour at all
  and the text is Claude's `Try "…"` placeholder. Claude's stash holds one draft: while the row above the composer's box
  ends with "draft stashed" (2.1.332), a draft is never stashed over it. Codex has no stash. Each of these refuses the
  reply, with the draft left as it was (hosted, and on `sidead`: hint `composerBusy`), and the phone gets the reply back
  unsent. `sidead` doesn't stash: any draft refuses. Nothing is typed into a Ghostty tab, whose prompt can't be read.
- A Stop hook that stopped waiting between the phone's look and the reply: the reply goes as to a finished session
  nothing waits on.

- `.queued` is the island's `queue`: delivered through the Stop waiter when the turn ends, at most
  5 per session (a sixth is 409 `cannot_deliver`, `details.hint = "queueFull"`). It needs a Stop
  hook that waits, which only Claude's does. The queue survives a relaunch. If the session ends or
  its turn ends with a hook that can't wait, the text is lost: `finished.resolve` with reason
  `queueDropped`, and a `health` push quoting it. An older phone only drops the session's finished row.
  With capability `replies.queue`, `RemoteSession.queued` lists what waits, in order, as `[{id, text}]` (left out
  when empty; a change sends the session again). `DELETE /v1/sessions/{id}/queue/{qid}` takes one out with no more
  than the pairing, as Take Back does. A reply with `replaces: <qid>` puts its text in that reply's place and is
  signed and judged as any reply. An id names a reply's words, so either is 409 `queue_changed` once the reply
  has gone or changed. With capability `replies.promote`, a reply with `promotes: <qid>` (Send Now) takes that reply
  out of the queue and delivers it in the same main-actor step the Stop hook's delivery runs in, by the table above as
  the session stands then (a finished turn waiting is followed up without `turnID`); one already gone is 409
  `queue_changed` and nothing is delivered; any other refusal, before or while typing, leaves it queued where it was,
  as does a delivery that never starts (put back after 30 s).
  `GET /v1/sessions/{id}/files?q=` (capability `files`) answers an `@` mention: up to 40 paths
  under the session's folder, relative to it, best match first; git lists them where it can, so ignored files stay out.
  `GET /v1/sessions/{id}/file?path=` (capability `files.read`) sends one file for the phone's viewer, with the
  pairing alone, as the transcript and its diffs go. Symlinks are followed and the real file must sit inside the
  folder's real path (403 `outside`); it is a regular file of at most 20 MiB (413) with no other hard link (403
  `linked`: a link inside the folder can be any file on the Mac), and not `.env*`, `*.pem`, `*.p12`, `*.pfx`, `id_rsa*` and the other SSH key names, `.netrc`,
  `.npmrc`, `.pypirc`, `.git-credentials`, or anything under a folder named `.git`, `.ssh`, `.aws`, `.gnupg`, `.docker`,
  `.kube`, `.codex`, `.azure`, `.gcloud` or `.terraform` (403 `secret`); `FileReads` in `FileMentions.swift` holds the
  whole list (other key and credential names, `*.key`, `*.p8`, `*.tfstate`, `auth.json`, …). Nothing under `~/Library`,
  `~/.claude`, `~/.config`, `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.docker`, `~/.kube` or `~/.codex` is sent, whatever the
  session's folder; and when that folder is the home folder, above it, or inside one of those, nothing whose path has a
  hidden part.
  With capability `replies.dropped`, `StateSnapshot.droppedReplies` keeps each such reply for 3 days
  (at most 20, on disk, across relaunches): `{id, sessionID, text?, at, device?, reason}`. `text` and
  `device` go only to the device that sent the reply, which takes the text back into the field once,
  by `id`, Queued turn or not. Other devices get `{id, sessionID, at, reason}` and do nothing. Reason
  `oldQueue` (an old queue file) has neither, for anyone: a phone gives back its own Queued turns in
  that session from before `at`. Hearing
  `finished.resolve` with `queueDropped`, a phone fetches `GET /v1/state` to learn which reply it was.
- `.followUp` and `.queued`-then-delivered both need `turnID` when the session is finished
  (missing: 422 `invalid_reply`; stale: 409 `turn_changed`), unless the reply carries `seen` or `promotes`, which
  follow up the turn that is finished now.
- With capability `replies.seen` the phone sends `seen` on every reply: the first of `ReplyMark.marks` for the
  session's row and finished turn when Send was pressed (running turn id, else finished turn id, else
  `status <statusAt>`). The Mac builds the same marks at delivery and answers 409 `session_moved_on` when `seen` is not
  among them, except: a reply from the same device carrying the same `seen` was delivered before and the session's
  newest turn in its own record (Claude's transcript, Codex's rollout, read then) is the one that reply started or
  joined: within 30 s of it, a turn begun after it whose prompt has its words, and from then on that turn's id, for
  an hour, while it is still the newest. Another turn since, someone at the Mac's say, or a record that can't be
  read refuses; a `status` mark, while the session isn't working; no turn
  named now (nothing to judge by); a retry whose first attempt is still followed (`ReplyReceipts`). The idempotency
  record replays an attempt under the same key before any of this runs. Not for `keys`.
- `keys` delivery is `ReplyResult.delivery = .typed`.
- For `replyTerminal` sessions `submit` applies too: a missing `submit` steers, and
  `submit: "queue"` behaves as `followUp`. While working they also list `.interrupt`
  (`InterruptResult.method = .turnInterrupt`) and `.followUp`.
- A reply that doesn't arrive sets `RemoteSession.flag = {kind: "unsent", text: …}`, quoting the
  first 80 characters of the message. For `replyTerminal`, that's a steer Codex dropped, still
  pending at an interrupt or unseen 30 s after the thread went idle: «Didn't reach Codex: "…"».
  For `replyInbox`, no hook took it from the inbox within 5 s, so the Mac took it back: «Didn't
  reach Claude: "…"». The next message that goes through clears it. It arrives in
  `session.upsert`; there is no separate event.
- With capability `replies.receipts`, a reply `.typed` into a Claude session (hosted, or its own terminal tab)
  is followed in Claude's transcript, and `RemoteSession.receipts` lists `[{id, stage, at, reason?}]` for each one
  (left out when there are none; a change sends the session again). `id` is the reply's `Idempotency-Key`; a
  retry `<key>:r<n>` reports under `<key>`. `stage`: `typed` (in Claude's composer, Enter pressed), `held`
  (Claude's `queue-operation` `enqueue`: it reads it once its current step ends), `read` (`remove` with reason
  `absorbed_mid_turn` or `delivered_to_agent`, a `queued_command` attachment, or a `user` line with the text),
  `unsent` (the pane's check found this reply wasn't submitted, Claude let go of it unread, a Stop took it back
  or left it in the prompt, or the session ended first; `reason` says which). Only `remove` reasons
  `absorbed_mid_turn` and `delivered_to_agent` count as read; any other says nothing. Each transcript line settles
  at most one reply, the oldest unsettled one it fits (the same text before only the same start), so two
  identical replies need two lines. A reply typed into a hosted pane whose session isn't listed yet (just started or
  continued) is followed by the pane's name, for retries and a Stop, and joins that session's `receipts` once it is
  listed; its transcript is read from then. A reply with no word for an hour is no longer followed and leaves `receipts`,
  so the phone keeps what it last knew. A settled receipt
  stays 5 minutes. A retry whose `<key>` the Mac typed and didn't give back, with the same words, is answered from that attempt, with
  the delivery it had (`.typed` or `.queued`), and not sent again. A plain Stop (`InterruptRequest.send` absent)
  in a hosted pane takes back the phone's replies the agent hasn't read (`typed` or `held`, not Codex's Tab
  queue): after Esc, once the prompt shows them and nothing else, and no one typed at the Mac meanwhile, the Mac
  clears it and they become `unsent` with reason "Stopped before Claude read it.", before answering. A prompt it
  can't tell for the phone's alone is left as it is and the replies become `unsent` with reason "The stop put it
  back in Claude's prompt on the Mac, unsent."; nothing showing within 2 s leaves them to the transcript. With
  `send: true` (Interrupt and Send) the cleared replies wait up to 30 s for the reply that follows, which the Mac
  types after them, oldest first and one per line, as one prompt; each receipt then moves on from that prompt.
  No reply in 30 s, or one that can't be typed, gives them back as a plain Stop does. With capability
  `interrupt.resend`, `resend: true` (the overdue bubble's one-tap Interrupt and Send) carries them the same way but
  no reply follows: the Mac types them as that one prompt as soon as the prompt is clear (hosted), or starts the next
  turn with them as soon as the interrupted turn has ended (Codex's shared server); a prompt that can't be typed, or
  a turn that doesn't end within 30 s, gives them back as a plain Stop does. An older Mac gets a plain Stop and the
  phone sends what comes back. The phone's
  states for a reply, and every transition, are in [reply-progress.md](reply-progress.md).
- Codex replies report under the same capability and stages. Typed into a hosted Codex (or its own tab), the
  rollout is the record, and it keeps no queue: `typed` until a `response_item` user `message` with the text
  (`read`); `unsent` when a turn ended without it (`task_complete`, or `turn_aborted` after an interrupt) and
  none started within 30 s, or the pane's check found it wasn't submitted. There is no `held`: nothing shows a
  steer waiting behind a running step. On the app server (`replyTerminal`), by `clientUserMessageId`: `held` once
  `turn/steer` answers (the running turn holds it until its step ends), `read` at the `userMessage` item with
  that `clientId` (or, after Codex's queue, the text), `unsent` as the flag above. A `.queued` reply (Tab, or
  `thread/queue/add`) is left out of `receipts` until it is `read` or `unsent`, so the phone keeps "After this
  turn". A plain Stop of an app-server session drops the steers it hasn't read, and they become `unsent` with
  reason "Stopped before Codex read it.". With `send: true` they wait up to 30 s for the reply that follows and go
  with it, ahead of it, as one `turn/start`; no reply in time, or a `turn/start` that fails, gives them back the
  same way. A reply that arrives before the interrupted turn has ended waits up to 5 s for it.
- Attachments: hosted sessions get each upload's Mac path pasted single-quoted (hosting, Images);
  everywhere else the paths are appended to the text, one per line.

### Transcript

```swift
public struct TranscriptRole: OpenEnum { public let rawValue: String }
// .user, .assistant, .tools, .thinking (Claude thinking, Codex reasoning summaries), .compact, .error

public struct TranscriptMessage: Codable, Hashable, Sendable, Identifiable {
    public var id: Int { seq }
    public let seq: Int                      // position in this generation, 0-based, dense
    public let uuid: String                  // transcript entry uuid (not unique: one entry can yield several messages)
    public let role: TranscriptRole
    public let at: Timestamp?
    public let model: String?
    public let durationMS: Int?              // .thinking: how long it thought
    public let inherited: Bool               // copied from the parent of a fork
    public let text: String?                 // markdown; nil for .tools
    public let textTruncated: Bool           // cut at 6,000 characters; GET …/messages/{seq} has it whole
    public let tools: [TranscriptTool]       // empty unless role == .tools
    public let images: [ImageRef]            // pasted images on a user message
    public var replyID: String?              // capability replies.echo: the reply this user row came from (its Idempotency-Key family)
}

public struct TranscriptTool: Codable, Hashable, Sendable, Identifiable {
    public struct Status: OpenEnum { public let rawValue: String }   // .running, .ok, .failed, .denied
    public let id: String                    // tool_use id (Claude) or call_id (Codex)
    public let name: String                  // "Bash", "Edit", "mcp__github__create_issue", "exec_command"
    public let summary: String               // one line, ≤ 400 chars (tool_summary in sessions.py)
    public let action: IslandAction?         // the same parse the island uses, cut to fit the 96 KiB tool budget
    public var status: Status
    public let startedAt: Timestamp?
    public var endedAt: Timestamp?
    public var output: String?               // result text, cut at 4,000 characters (see Size bounds)
    public var outputTruncated: Bool
    public var diffs: [FileDiff]             // Edit/Write structuredPatch, Codex FileChange
    public var images: [ImageRef]            // Read results, MCP and browser screenshots, Codex screenshots
    public let subagent: String?             // Task tool: the subagent's description
    public var agentID: String?              // the subagent's id once its result names it (opens its own transcript)
    public var todos: [TranscriptTodo]?      // TodoWrite, TaskCreate/TaskUpdate, Codex update_plan
    public let plan: String?                 // ExitPlanMode's plan
    public let group: Bool                   // Codex exec call with child commands: the phone folds it
    public let parent: String?               // on a Codex child command: the id of its exec, so the phone groups
                                             //  children under the right exec when several share a row
}

public struct TranscriptTodo: Codable, Hashable, Sendable {
    public struct Status: OpenEnum { public let rawValue: String }   // .pending, .inProgress, .completed
    public let text: String
    public let status: Status
    public let activeForm: String?
}

public struct ImageRef: Codable, Hashable, Sendable, Identifiable {
    public struct Source: OpenEnum { public let rawValue: String }
    // .read, .mcp, .pasted, .screenshot (Codex), .view (Codex ImageView / local_image), .other
    public let id: String                    // SHA-1 of the bytes; also the ETag
    public let mime: String
    public let bytes: Int
    public let width: Int?
    public let height: Int?
    public let source: Source
    public let name: String?                 // file name when it came from one
    public let seq: Int?                     // the transcript row it sits in (gallery listings; nil inside a row)
}

public struct FileDiff: Codable, Hashable, Sendable {
    public struct Change: OpenEnum { public let rawValue: String }   // .modified, .added, .deleted, .renamed
    public let path: String
    public let oldPath: String?
    public let change: Change
    public let additions: Int
    public let deletions: Int
    public let hunks: [DiffHunk]
    public let truncated: Bool               // more than 2,000 lines; the rest is left out
}

public struct DiffHunk: Codable, Hashable, Sendable {
    public let oldStart: Int, oldCount: Int, newStart: Int, newCount: Int
    public let lines: [String]               // each starts with " ", "+", "-" or "\"
}

public struct TranscriptPage: Codable, Hashable, Sendable {
    public let sessionID: SessionKey
    public let generation: String            // changes when the Mac rebuilds this transcript's view
    public let messages: [TranscriptMessage] // ascending seq
    public let replaced: [TranscriptMessage] // after=: rows at or below the cursor's seq that changed since it (ascending)
    public let reset: Bool                   // the cursor was from another generation; this is the newest page
    public let before: Cursor?               // nil at the start of the conversation
    public let after: Cursor                 // continue forward: covers every row and revision in this page
    public let hasMoreAfter: Bool
    public let count: Int                    // messages in this generation
    public let inheritedBefore: Int          // inherited messages before the page (fork display)
    public let agentID: String?              // set when this page is a subagent's own transcript
    public var context: [TranscriptMessage]? // context=<n> (capability transcript.context): rows a reader reads before messages
}
```

- `seq` is the row index of the `views` table in `sessions.db`, which `update_view` only appends
  to. Consecutive tool calls merge into one `.tools` message, so a message can grow after it was
  first sent; the stream then sends `transcript.replace` for that `seq`.
- **Cursors are revision-aware and opaque.** The Mac encodes generation, seq and the session's
  revision counter (bridge, Cursors); the phone stores the latest `after` it was given (from a
  page or a `TranscriptDelta`) and sends it back unchanged, in REST paging and in `subscribe`. It
  never builds one. `after=c` returns new rows past `c` plus, in `replaced`, every older row whose
  revision is newer than `c`, so a tool result that landed while the phone was away is repaired.
- `generation` is new whenever `update_view` rebuilds a session's rows from offset 0 (the file's
  head changed). A cursor from another generation gets `reset: true` and the newest page over
  REST paging by `after`; `GET …/messages/{seq}?generation=` with a stale generation is 410.
- **Size bounds.** The bridge squeezes each tool under 96 KiB encoded (cutting `IslandAction`
  strings, `output` past 4,000 characters, and diff hunks, each marked truncated) and splits a run
  of tool calls into a new `.tools` row every 8 tools, so one row stays under about 800 KB and a
  long run of steps becomes several rows, never one unbounded one. `GET …/messages/{seq}` has
  everything. One event or page stays under the 1 MiB frame limit: the server packs
  `transcript.append` rows into events up to 900 KiB (a single large row travels alone) and
  shortens a page (setting `hasMoreAfter`) to stay under it.

- **Byte budget (capability-free, additive).** A page also stops at about 96 KiB of stored row JSON (`--max-bytes` to the
  bridge; always at least one row). `before` then points at the first row left out, exactly as when the row limit cuts a page,
  so a client that pages by `before` needs no change; one that assumed fifty rows gets fewer on a heavy session. A page for
  `after=` is cut the same way and says `hasMoreAfter`. The stream's catch-up allows 384 KiB, past which it sends
  `transcript.reset`.
- **Opening context (`transcript.context`).** The newest page of a long turn can be all steps, which a phone folds behind one
  line ("Working for 4m"), so it would show nothing to read. A phone asks the newest page (no cursor) with `context=<n>` (1–4,
  the phone sends 2) and gets, in `context`, the rows before `messages` back to the conversation's last `n` prompts that a
  reader reads: the prompts, the agent's replies and notices, ascending seq, with the steps and thinking between them left out.
  Both share the page's byte budget: `messages` gives up its oldest rows to make room (its prompts and replies then join
  `context`, at least one row stays), then `context` its oldest. `context` is empty when `messages` holds the `n` prompts or
  starts the conversation, and absent on every other page and from a Mac without the capability (an older phone never asks).
  `before` still points before `messages`, so paging back from it brings the left-out rows, then the rows before `context`;
  a phone keeps its `context` rows above the page, where `seq` jumps where rows were left out, and pages those rows in when the
  reader opens the steps. Without the capability a phone pages back by `before` until it holds `n` prompts (three pages at
  most). Over 80 long Claude transcripts that came to one round trip of 20 KiB gzipped (median; 30 KiB at most) where paging
  back took up to four, 33 KiB (median) and 86 KiB at most.
- **One message, one row (`replies.echo`).** The Mac keeps what phones sent (reply key, words, time; 100 a session, 24
  hours, in memory) and names, once and for good, the user row each became with `replyID` (the key without a retry's
  `:r<n>`), however the words reached the agent: typed, a Stop hook's feedback, the inbox. A row whose prompt ends with
  a reply of at least 24 characters (whitespace aside) is that reply's too: an older Mac typed it after a draft left in
  the prompt, and the agent got both as one prompt. The phone then shows that row, as the agent got it, in its bubble's
  place; without `replyID` it settles a bubble on such a row by words and time the same way. A phone settles its own
  bubble by that id in any stage, an offline one and one a refetch crossed included, and never lets a row named for
  another reply settle it by words. Rows with no `replyID` (an older Mac, a restart) are settled by words and time as
  before. A reply is kept from before it is sent, as its row can show first, and dropped when the Mac refuses it, at the
  plan or in the send, with any row it named meanwhile: a retry under a new key names the row it becomes.
- **Open once, then resume.** A phone fetches the newest page once per session, pages earlier ones on scroll, and keeps what it
  has with the `generation` and the two cursors (`before` of its first row, `after` of its last). Reopening, a reset or a
  reconnect asks `after=<cursor>`: an empty page (about 200 bytes) when nothing changed, the new rows and `replaced` otherwise,
  `reset: true` with the newest page when the generation changed. Rows already held are kept as they are (same `seq`, same
  order); only a generation change replaces them.

### RemoteAccount

```swift
public struct RemoteAccount: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let email: String
    public let provider: AgentProvider
    public let ready: Bool
    public let active: Bool                  // holds the Mac-wide login for its provider
    public let usage: AccountUsage?          // moved type: windows, stale, extra, capacity
    public let readAt: Timestamp?            // when `usage` was read; the phone shows its age when stale
    public let sessions: Int                 // live sessions running on it
}
```

### HostedSession and RemoteProject

```swift
public struct HostedSession: Codable, Hashable, Sendable, Identifiable {
    public var id: String { name }
    public let name: String                  // sa-<project>-<4hex>
    public let agent: AgentProvider
    public let cwd: String
    public let project: String
    public let worktree: Worktree?
    public let sessionID: SessionKey?        // the RemoteSession running in it, once known
    public let createdAt: Timestamp
    public let macAttached: Bool
    public let viewers: Int                  // phone terminal viewers
    public let alive: Bool                   // pane still running (remain-on-exit keeps dead panes)
    public let exitStatus: Int?
}

public struct Worktree: Codable, Hashable, Sendable {
    public let path: String
    public let branch: String
}

public struct HostedAttention: Codable, Hashable, Sendable {   // event "hosted.attention"
    public struct Kind: OpenEnum { public let rawValue: String }   // .trust, .screen, .unsent
    public let name: String
    public let kind: Kind
    public let text: String                  // the last screen lines, or the trust dialog's question
}

public struct StartHosted: Codable, Hashable, Sendable {
    public let cwd: String                   // a RemoteProject.path
    public let agent: AgentProvider
    public let model: String?
    public let effort: String?
    public let worktree: Bool                // new worktree on sidea/<name>
    public let accountID: String?            // nil: its project's account, else whatever the shell line picks
    public let prompt: String?
    public let attachments: [String]         // Upload ids
    public let resume: String?               // conversation id to resume
    public let fork: Bool
    public let openOnMac: Bool?              // also attach a Mac terminal tab; sent only to a Mac listing hosted.show
}

public struct RemoteProject: Codable, Hashable, Sendable, Identifiable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let gitRoot: String?
    public let branch: String?
    public let branches: [String]            // up to 20, most recently committed first
    public let lastUsedAt: Timestamp?
    public let liveSessions: Int
}

public struct PastSession: Codable, Hashable, Sendable, Identifiable {   // search results
    public let id: String
    public let agent: AgentProvider
    public let title: String
    public let project: String
    public let cwd: String?
    public let branch: String?
    public let firstAt: Timestamp?
    public let lastAt: Timestamp?
    public let snippet: String?
    public let snippetUUID: String?
}
```

### Pairing, hello, capabilities

This is the one pairing and hello schema. [mac-server](mac-server.md#pairing) implements the Mac
half, [relay-and-release](relay-and-release.md#key-exchange-at-pairing) uses the keys it produces,
[ios-app](ios-app.md#41-onboarding-and-pairing) draws it. Fixtures `Pair*.json`, `Hello.*.json`
and `PairingTranscript.*.json` (known keys with the expected comparison code) freeze it.

```swift
public struct Capability: OpenEnum { public let rawValue: String }
// Mac: "events", "transcript.stream", "images", "diffs", "answers.questions", "answers.plans",
//      "reply.note", "reply.followUp", "interrupt", "interrupt.nextStep", "uploads", "hosted",
//      "terminal", "terminal.scroll", "continueOnPhone", "push", "liveActivity", "search", "options",
//      "history", "restart", "restart.agent", "restart.agent.images", "ports", "quit", "mac", "cleanup", "autopilot", "worth", "incidents",
//      "autopilot.toggle", "autopilot.answers", "accounts.use", "rotation", "update.check", "lan", "setup", "reply.terminal",
//      "reply.inbox", "screen", "screen.on", "transcribe", "moves", "call", "call.handsFree", "call.report", "call.setup", "transcript.context", "providers"
// Another computer running Side A pairs like a phone and names itself with "computer".
// Phone: the same names for what it can render or use.
// With "reply.terminal", a Codex session that isn't hosted and lacks .replyTerminal was started
// outside Codex's shared server (--no-daemon, --profile, -c); the phone says "Started outside
// Codex's shared server: replies arrive only after it finishes."
// With "reply.inbox" the Mac has Claude's inbox hooks installed; a Claude session that isn't hosted
// and lacks .replyInbox has no hook waiting yet (it started before the install and hasn't finished
// a turn since).

public struct MacInfo: Codable, Hashable, Sendable {
    public let id: String                    // SHA-256 of machine-id, hex, first 16; the phone's key for this Mac
    public let name: String
    public let os: HostOS?                   // what kind of computer: absent means macos (a Mac that predates the field)
    public let headless: Bool?               // no screen or windows of its own (a Linux daemon); absent means false
}

/// Open: a value this phone doesn't know decodes and is kept, and reads as a computer that isn't a Mac.
public struct HostOS: OpenEnum {             // "macos", "linux", "windows", "wsl" (a Linux daemon on a Windows machine)
    public let rawValue: String
}
// A Mac sends os: "macos". The phone keeps it with the paired host's name (so it is known while disconnected) and
// updates it from every trusted hello; a hello that sends none changes nothing. It words the phone's copy: "Mac" for
// macos, the host's name or "your computer" for anything else; the screen key bar offers Ctrl, Alt, Super or Win and
// Shift in place of ⌘ ⌥ ⌃ ⇧, and the wire `ScreenKey` modifier names (`command`, `option`, `control`, `shift`) stay.
// The host sends its own words in `ScreenRefused.message`; the phone shows them as received.

public struct Hello: Codable, Hashable, Sendable {
    public let protocolVersion: Int          // 1
    public let minProtocol: Int
    public let maxProtocol: Int
    public let app: String                   // "0.6.0"
    public let build: Int
    public let mac: MacInfo
    public let capabilities: Set<Capability>
    public let minClientBuild: Int?          // below this the phone must update
    public let epoch: String                 // random per app launch
    public let serverTime: Timestamp
    public let paired: Bool?                 // set only when a valid token was sent
    public let remoteOn: Bool                // the Remote switch
    public let endpoints: Endpoints          // where this Mac listens now; the phone updates its copy on every hello over the pinned key
    public let keyID: String                 // first 8 bytes of the SPKI SHA-256, hex: which key is in use (reports, Test Connection)
}

public struct Endpoints: Codable, Hashable, Sendable {
    public let tailnet: String               // the primary address: the tailnet one ("100.101.12.4:47800"),
                                             // else the best LAN one when the Mac has no Tailscale
    public let name: String?                 // MagicDNS name with port, when the tailnet has MagicDNS
    public let lan: String?                  // "192.168.1.20:47800", only with Wi-Fi pairing on; = lans?.first, for older phones
    public let lans: [String]?               // every eligible LAN host:port, best first; only with Wi-Fi pairing on
}
// The phone tries `tailnet`, then `name`, then each of `lans` (or `lan` from a Mac that predates
// `lans`), de-duplicated. After every hello that passed the pinned TLS check it takes these
// addresses into its rotation and stores them, so a LAN address learned after pairing is used
// without relaunching or re-pairing.

public struct DeviceInfo: Codable, Hashable, Sendable {
    public let name: String                  // "Arne's iPhone"
    public let model: String                 // "iPhone18,1"
    public let system: String                // "iOS 27.0"
    public let app: String
    public let build: Int
    public let capabilities: Set<Capability>
}

public struct PairRequest: Codable, Hashable, Sendable {
    public let code: String                  // 8 Crockford base32 characters, from the QR; "-" and case ignored
    public let device: DeviceInfo
    public let deviceID: String              // 16 random bytes, base64url; also the relay's deviceId
    public let devicePublicKey: String       // X25519, 32 raw bytes, base64url
    public let deviceSecretHash: String      // base64url(SHA-256(deviceSecret)); deviceSecret = 32 random bytes, kept on the phone
    public let serverKeyHash: String         // base64url SHA-256 of the SPKI the phone saw on this connection
    public let replaces: String?             // an old deviceID of this phone (re-pairing); removed on Pair
    public let confirmKey: String?           // base64url X9.63 P-256 public key, 65 bytes; Secure Enclave, usable only after
                                             // Face ID (.biometryCurrentSet); verifies X-SideA-Confirm signed "c"
    public let unlockKey: String?            // the same for a key usable while the phone is unlocked; verifies signatures signed "u"
}

public struct PairPending: Codable, Hashable, Sendable {   // 202 from POST /v1/pair
    public let attemptID: String             // lowercased UUID; names this attempt in the wait call and on the Mac
    public let nonce: String                 // 16 random bytes from the Mac, base64url: the pairing nonce
    public let macPublicKey: String          // X25519 the Mac made for this device, 32 raw bytes, base64url
    public let expiresAt: Timestamp          // 60 s: approve on the Mac before then
}

public struct RelayInfo: Codable, Hashable, Sendable {
    public let url: String                   // "https://push.getsidea.com"
    public let installID: String             // the Mac's relay install id
    public let keyID: String                 // 4 bytes, base64url: names the push key both sides derived
}

public struct PairResponse: Codable, Hashable, Sendable {   // 201 from POST /v1/pair/{attemptID}/wait
    public let token: String                 // "sa1_" + base64url(32 random bytes); shown once
    public let deviceID: String
    public let mac: MacInfo
    public let relay: RelayInfo?             // nil when the Mac has no relay install yet (M0, M1)
    public let hello: Hello
}

public struct PushRegistration: Codable, Hashable, Sendable {
    public struct Environment: OpenEnum { public let rawValue: String }   // .sandbox, .production
    public let apnsToken: String             // hex
    public let bundleID: String              // the app's main bundle id; the relay's apns-topic, + ".push-type.liveactivity" for
                                             // Live Activity tokens. Debug: com.arnenoori.sidea.remote.dev
    public let apnsEnvironment: Environment  // fixed at build time: Debug sandbox, Release production; never read from the profile
    public let pushToStartToken: String?     // Live Activity
    public let activityTokens: [String: String]   // activity id → update token
    public let prefs: NotificationPrefs
}
// Decoding: a missing bundleID is "com.arnenoori.sidea.remote"; a missing apnsEnvironment falls back to the
// pre-rename key `environment`, then "production". Encoding writes only bundleID and apnsEnvironment.
// The relay accepts only allowlisted bundle ids and sends to api.sandbox.push.apple.com for sandbox.

public struct NotificationPrefs: Codable, Hashable, Sendable {
    public let requests: Bool, questions: Bool, plans: Bool, finished: Bool, limits: Bool
    public let timeSensitiveRequests: Bool
    public let liveActivity: Bool
    public let suppressWhileWatching: Bool   // "Don't notify while I'm watching the session"
    public let macQuiet: Bool?               // "Mac goes quiet": nil from a phone that predates it, which gets none
}
```

**Flow.** The journey and its copy are in [setup](setup.md#pairing-sheet); this is the wire.

1. The Mac's pairing sheet makes a code and shows a QR code (format v2):
   `https://getsidea.com/pair#v=2&a=<tailnet address:port>[&l=<LAN address:port>[,<LAN address:port>…]]&fp=<base64url SHA-256 of the SPKI>&n=<Mac name>&m=<MacInfo.id>&t=<tailnet name>&c=<code>`
   (before 0.5.47 the Mac showed the same fragment under `sidea-remote://pair#…`; phones take both).
   `l` lists every LAN address, comma-separated, best first. With no Tailscale on the Mac, `a` is
   the best LAN address. A code whose `i`, `r` and `p` name the relay (see tunnel.md) may leave out
   `a` and `l`; `fp` is still required, and the relay origin must pass `RelayRoute.allowed`.
   One address serves REST and WebSocket, so there is no separate WebSocket URL. From the QR code
   the phone pins `fp` before sending anything. Before posting the code the phone says
   `GET /v1/hello` to `a`, then to each `l` address in turn, about 4 s each, under the same trust.
   It moves to the next address only when one can't be reached (cannot connect, cannot find host,
   timed out, connection lost, offline). Any HTTP answer, a hello, or a TLS key other than `fp`
   ends the search, and that address is used for the rest of pairing. The phone checks
   `minProtocol`, `maxProtocol` and `minClientBuild` from that hello before spending the code.
   Pairing is by the QR code or its link: the phone never offers a typed address or code, so it always has `fp` and
   pins it from the first byte. (Typed pairing, which accepted the key seen on the first hello, was
   removed after the security audit: its comparison code could be ground offline.) While the sheet
   stays open, an expired code is replaced automatically up to six times; each code still lasts
   five minutes and is single use.
2. The phone makes an X25519 key pair, a `deviceID` and a `deviceSecret`, and posts
   `PairRequest`. A right code with no attempt pending gets 202 `PairPending`. A wrong code
   counts a try (401 `bad_code`; the fifth burns the code, 410 `code_expired`). A right code while
   another attempt is pending voids the code and both attempts (409 `code_busy`; the Mac says "Two
   devices used this code. Start again."), so a racing attacker is visible, never silently first.
   With no sheet open: 404 `no_pairing`.
3. Both sides compute the **comparison code** (the SAS), a truncated hash of both public keys, the
   pairing nonce and the code:
   `c = SHA-256("sidea-pair-v1" ‖ len‖code ‖ len‖nonce ‖ len‖macPublicKey ‖ len‖devicePublicKey ‖ len‖spki [‖ len‖confirmKey ‖ len‖unlockKey])`,
   where each `len` is a 2-byte big-endian length, `code` is the normalized code as UTF-8
   (uppercase, `-` and whitespace removed, no Crockford mapping), the other fields are raw bytes,
   and `spki` is the TLS key hash (the Mac's own on the Mac; `fp` from the QR code on the phone);
   the code is `UInt64(bigEndian: c[0..<8]) % 1_000_000`, zero-padded to six digits shown
   `482 913`. When the phone sends either confirm key, both follow as raw X9.63 bytes, each
   zero-length when absent. With neither, the code is what it was before confirm keys, and a key
   stripped on the way changes the Mac's code but not the phone's. Push-key salts (installID,
   deviceID) and envelope AAD strings are UTF-8 text too. It does not depend on a TLS exporter. The
   phone shows it ("On MacBook Pro, check that the code matches, then click Pair."); the Mac's
   sheet names that exact attempt: **Pair “Arne’s iPhone”?**, "Does it show the same code?"
   over **482 913**, with Codes Don't Match and Pair. An agent that read the code off the screen and
   raced the phone gets a different comparison code from the one on the user's phone, and a
   substituted TLS key changes it too.
4. The phone long-polls `POST /v1/pair/{attemptID}/wait` (held up to 60 s). On Pair: 201
   `PairResponse` (and, with `replaces`, the old record is removed). Cancel: 403 `declined`. Codes
   Don't Match: 403 `sas_mismatch`. Nobody clicked within 60 s: 408 `confirm_timeout`. Cancel on the phone:
   `DELETE /v1/pair/{attemptID}` voids the attempt, so it can no longer be confirmed on the Mac. No
   body, no token, always 204 whatever the attempt's state; a wait whose connection drops without a
   re-poll within 3 s does the same. The token exists in clear only in that response.
5. Both derive the push key (relay-and-release, Key exchange at pairing) from the X25519 shared
   secret, `installID` and `deviceID`, and throw away the X25519 private keys. The phone's own
   relay credential is `d1.<installID>.<deviceID>.<base64url(deviceSecret)>`; the Mac registers
   `deviceSecretHash` with the relay and never sees the secret.

The device then shows in Settings > iPhone with Unpair. The Live Activity attribute `macID` is
`base64url(SHA-256("SideA macID v1\n" + installID)[0..<12])`, which the relay computes from the
install id when it starts the activity (`PushVector.request` pins the value).

`POST /v1/devices/rekey` repeats step 5 with fresh X25519 keys (body `{devicePublicKey}`, 200
`{macPublicKey, keyID}`) for the 30-day push-key rotation.

### Signed confirms

Header `X-SideA-Confirm: v1.<unix seconds>.<c|u>.<base64url DER ECDSA-SHA256>`, where `c` is the
confirm key and `u` the unlock key (both registered in `PairRequest`). The signed bytes are the
UTF-8 string `sidea-confirm-v1\n<macID>\n<deviceID>\n<purpose>\n<subject>\n<unix seconds>`. No
field may hold a newline, and request and session ids may not hold `:`.

| purpose | sent on | subject |
|---|---|---|
| `allow` | `POST /v1/requests/{rid}/answer` for a gated or destructive request (the phone may sign any allow; the Mac requires it for `.unlock` and `.biometric` gates) | `<rid>:allow`, `<rid>:always:<suggestionID>`, `<rid>:approvePlan:acceptEdits` or `:askEdits`, or `<rid>:answers:<base64url SHA-256 of the answers re-encoded as sorted-key JSON>` (the Mac hashes the answers it decoded, not the raw body) |
| `allow` (deny with a message) | the same, with a `deny` whose `message` is more than whitespace | `<rid>:deny:<base64url SHA-256 of the message's UTF-8, as sent>` |
| `allow` (switching mode) | the same, with `AnswerBody.mode` | `<rid>:allowMode:<mode>` |
| `settings` | `POST /v1/sessions/{id}/settings`, always; `POST /v1/hosted` when `permissionMode` raises | `<sessionID>:<base64url SHA-256 of the SettingsChange as sorted-key JSON>`; for a start, `start:<base64url SHA-256 of the StartHosted as sorted-key JSON>` (the Mac hashes what it decoded) |
| `terminal` | the `/v1/ws/term` upgrade | the session's terminal name |
| `screen` | the `/v1/ws/screen` upgrade, always, and only by the confirm key | the mode, `view` or `control` |
| `trust` | `POST /v1/hosted/{name}/trust`, always, and only by the confirm key (trusting a folder grants the agent access) | `<name>:<base64url SHA-256 of the hosted session's cwd>` |
| `account` | `POST /v1/accounts/{id}/use`, always, and only by the confirm key (the Mac-wide login moves every new session) | `<accountID>:use` |
| `autopilot` | `POST /v1/autopilot`, always, and only by the confirm key, on or off | `enabled:true` or `enabled:false`, from the `AutopilotChange` the Mac decoded |
| `autopilot` (answers) | `POST /v1/autopilot/answers`, always, and only by the confirm key, on or off | `answers:enabled:true` or `answers:enabled:false`, so a signature for Autopilot itself never turns this on |
| `autopilot` (continues) | `POST /v1/autopilot/continues`, always, and only by the confirm key, on or off | `continues:enabled:true` or `continues:enabled:false` |
| `rotation` | `POST /v1/accounts/{id}/priority`, `POST /v1/accounts/{id}/auto`, `POST /v1/rotation/swap-at`, `POST /v1/rotation/follow-fable`, always, and only by the confirm key | `<accountID>:priority:<level>`, `<accountID>:auto:true` or `:auto:false`, `swapAt:<percent>`, `followFable:true` or `:false`, each from what the Mac decoded |
| `call` | `POST /v1/sessions/{id}/call`, always, by the unlock key (a call spends the Mac's OpenAI credit) | `<sessionID>:<base64url SHA-256 of the offer SDP's UTF-8>` |
| `call` (hands-free) | `POST /v1/sessions/{id}/call` with `handsFree: true`, only by the confirm key (the grant lifts Face ID from the call's instructions) | `<sessionID>:<base64url SHA-256 of the offer SDP's UTF-8>:handsFree` |
| `callSetup` | `POST /v1/call/settings`, always: by the unlock key, and only by the confirm key when it has `on: true` (calls spend the user's OpenAI credit) | `settings:<base64url SHA-256 of the CallSettingsChange as sorted-key JSON>` (`ConfirmMessage.subject(callSettings:)`; the Mac hashes what it decoded) |
| `callSetup` (key) | `POST /v1/call/key`, always, and only by the confirm key (the key spends the user's OpenAI credit) | `key:<base64url SHA-256 of the key's UTF-8>` (`ConfirmMessage.subject(callKey:)`), so the signature names the key without holding it |
| `callSetup` (key removed) | `DELETE /v1/call/key`, always, and only by the confirm key | `key:remove` (`ConfirmMessage.removingCallKey`) |
| `callSetup` (sample) | `GET /v1/call/voices/{voice}/sample` when the Mac would make a live sample, by the unlock key (a sample already made needs none) | `sample:<voice>`, or `sample:<voice>:retry` with `?retry=1` (`ConfirmMessage.subject(sample:retry:)`) |
| `keys` | a `.keys` reply, always, and only by the confirm key | `<sessionID>:<base64url SHA-256 of the keys' raw values joined by "\n">` |
| `settings` (start) | `POST /v1/hosted`, always | `start:<base64url SHA-256 of the StartHosted as sorted-key JSON>` |
| `action` | see below | `<action>:<target>:<base64url SHA-256 of the body as sorted-key JSON, or empty>` |

`action` calls, with `ConfirmAction` raw value and target:

| action | call | target | key |
|---|---|---|---|
| `reply` | `POST /v1/sessions/{id}/reply` (text) | session id | `ConfirmPolicy.reply`: unlock; confirm if the session's mode raises or is unknown, or the text starts with `!` (its first code point past whitespace, newlines, and control and format characters: `ConfirmPolicy.lead`). Unlock for a session that runs without asking when the reply names (`call`) the hands-free proposal waiting on this device's live call under its grant, word for word, from its turn, under the first key that named it, and the text is `grantable` (no `!` or `/` command, no hidden characters) (Calls) |
| `restart`, `continue` | `POST /v1/sessions/{id}/restart`, `/continue` | session id | `ConfirmPolicy.session`; a restart also `ConfirmPolicy.restart`: confirm if its `permissionMode` raises or its `message` starts with `!` |
| `quit`, `compact`, `review` | `POST /v1/sessions/{id}/quit`, `/compact`, `/review` | session id | unlock |
| `quitIdle` | `POST /v1/sessions/quit-idle` | empty | unlock |
| `endHosted` | `DELETE /v1/hosted/{name}` | name | unlock |
| `stopServer`, `preview` | `POST /v1/sessions/{id}/ports/{port}/stop`, `/preview` | `<id>:<port>` | unlock |
| `macSettings` | `POST /v1/mac/settings` | empty | unlock |
| `archive`, `restore` | `POST /v1/cleanup/archive`, `/restore` | empty | unlock |
| `removeWorktree` | `DELETE /v1/worktrees/{id}` | id | unlock |
| `moveNow` | `POST /v1/autopilot/move` | empty | unlock |
| `title` | `POST /v1/history/{id}` with a `title` | conversation id | unlock |
| `checkpoint` | `POST /v1/sessions/{id}/checkpoint` with a `text` | session id | unlock |
| `quickCommands` | `POST /v1/quick-commands` | empty | unlock |

`Hello.capabilities` has `confirm.actions` once a Mac requires these. A phone seeing it asks for
Face ID before sending a call that needs the confirm key. A Mac without it ignores the extra header.
`Hello.minClientBuild` is 12: an authenticated call other than the open routes from an
`X-SideA-Client` with an older build gets 426 `upgrade_client`, and the phone shows its update
state. That header is a courtesy to old phones; the signatures are the enforcement.
A 401 is not recorded under its Idempotency-Key, so re-signing and resending runs the call.
`POST /v1/hosted` with a prompt starting with `-` (after whitespace) gets 422 `leading_dash`.

A `deny` without a message and a `terminal` answer (handing the request back to the CLI) are never signed. A deny's
message reaches the agent as the user's words, so it is signed as a reply is; a phone from before that is told to update
or to deny without one.
A settings change is signed by the unlock key, or by the confirm key after Face ID when it enters a
mode that `raises` (`confirm_required` `details.level = biometric` otherwise). The phone never
offers a raise from the Lock Screen, a notification action or a widget.
Every `/v1/ws/term` upgrade carries a fresh `terminal` signature by the confirm key (Face ID); the
Mac refuses the upgrade without one (`confirm_required`, `details.level = biometric`). The Mac
accepts a time within ±120 s and remembers signatures for 5 minutes to refuse replays.
A resend under an Idempotency-Key the Mac has already seen from the same device gets the stored
response before any signature check, so an outbox resend after a lost response isn't refused as a
replay. It replays the stored answer and never performs the action again.
`Hello.capabilities` has `confirm.signed` once the Mac enforces this; the phone signs whenever it
has keys, either way. Pairings made before confirm keys have none: the Mac answers
`confirm_required` with `details.hint = pairAgain`. The phone then offers Pair Again above its sessions, and so does a
phone with no keys of its own for a Mac with `confirm.signed`. A Pair Again makes its keys beside the ones in use and
signs with them only once the new pairing is saved, so a pairing that fails or is cancelled keeps signing.
SideAProtocol's `ConfirmMessage` and `ConfirmSignature` build and check these on both sides.

### Errors

```swift
public struct ErrorCode: OpenEnum { public let rawValue: String }

public struct APIError: Codable, Hashable, Sendable, Error {
    public let code: ErrorCode
    public let message: String               // plain English, safe to show
    public let retryable: Bool
    public let details: [String: String]?
}
// Body: {"error": {"code": "already_resolved", "message": "…", "retryable": false, "details": {…}}}
```

This envelope is the only error body anywhere in the API, REST and WebSocket alike; mac-server's
routes and the hosting endpoints return it too.

| Status | Codes |
|---|---|
| 400 | `bad_request`, `bad_json`, `missing_idempotency_key` |
| 401 | `unauthorized` (missing, unknown or revoked token), `bad_code` (pairing), `confirm_required` and `confirm_invalid` (`details.level`: `unlock`, `biometric`; `details.hint`: `pairAgain` when the device has no confirm keys; `details.reason`: `invalid`, `replayed` or `malformed`. Replay is keyed on the signed message and the signature's `r`, so a fresh signature in the same second is accepted and a copy, even a malleated one, is not) |
| 403 | `declined` (pairing cancelled on the Mac), `sas_mismatch` (Codes Don't Match), `forbidden_origin`, `call_not_owner`, `forbidden` (a linked computer asked to set or remove the call key, or to turn calls on: only a phone may) |
| 404 | `not_found`, `session_not_found`, `request_not_found`, `image_not_found`, `port_not_found`, `no_pairing` (no pairing sheet open), `call_not_found`, `call_no_sample` (no sample of that voice: the voice is unknown, or OpenAI won't speak it), `call_not_made` (a live sample not made yet, asked without the signature that makes one: not a 401, which would drop the client's cached reads) |
| 408 | `confirm_timeout` (nobody clicked Pair within 60 s) |
| 409 | `already_resolved` (`details.by`, `details.answer`), `session_waiting`, `cannot_deliver` (`details.hint`), `not_hosted`, `in_progress`, `turn_changed`, `code_busy`, `outcome_unknown` (see Idempotency), `worktree_kept`, `nothing_to_move`, `account_not_ready` (the account is signed out or its login expired), `request_pending` (keys refused while a destructive request is open on the session), `gate_changed` (the gate rose between showing and answering; refetch and review), `call_busy`, `call_proposal_gone`, `call_no_key` (calls turned on, or a sample asked for, with no OpenAI key on the Mac) |
| 410 | `cursor_expired` (`messages/{seq}` with a stale generation), `code_expired` |
| 413 | `too_large`, `transcribe_too_long` |
| 415 | `unsupported_media` |
| 421 | `bad_host` |
| 422 | `invalid_answer` (`details.reason`: `not_allowed`, `needs_confirm`, `unknown_suggestion`, `unknown_option`, `incomplete`, `too_long`), `idempotency_mismatch`, `invalid_reply`, `call_key_invalid` (OpenAI refused the key the phone sent; it wasn't saved. `details.reason`: `wrong` (not a key OpenAI knows), `credit` (the account has no credit), `permission` (the key can't use the audio models); a phone reads a missing reason as `wrong`) |
| 426 | `upgrade_client`, `upgrade_mac` |
| 429 | `rate_limited` (`Retry-After` header), `transcribe_limited` (dictation's per-phone spend limit, `Retry-After`), `call_limited` (the hour's call minutes, `Retry-After`) |
| 502 | `transcribe_key_refused` (the provider refused the Mac's key), `transcribe_failed` (the provider's own error, in `message`), `call_key_refused`, `call_failed` |
| 503 | `remote_off`, `not_ready` (bridge starting), `tmux_missing`, `transcribe_no_key` (no speech-to-text key on the Mac), `call_off` (Calls off, or no key), `busy` (the Mac's main thread or task pool has stopped running work; `details.what`: `main` or `tasks`, `details.seconds`; `Retry-After: 5`; see Busy and ping) |
| 504 | `transcribe_unreachable` (the Mac couldn't reach the provider, or it didn't answer in 90 s), `call_unreachable` |

`retryable` is true only for 429, 503 and `in_progress`; clients retry exactly those (and network
failures) and nothing else.

## REST

### Rules for every endpoint

- **Auth.** `Authorization: Bearer sa1_…`. The server hashes it (SHA-256) and compares against
  the hashes in its Keychain in constant time. A missing, unknown or revoked token is 401 with no
  hint of which. Revoking a device also closes its sockets with 4401.
- **Idempotency.** Every `POST` and `DELETE` (the server allows only GET, POST and DELETE) except the `/v1/pair` routes (including `DELETE /v1/pair/{attemptID}`) requires
  `Idempotency-Key` (≤ 128 characters; the client sends a UUID from its outbox; missing is 400
  `missing_idempotency_key`). `POST /v1/transcribe` is the other exception: it changes nothing, and
  a record would keep the words it answers on disk. The server keeps one record per `(deviceID, key)`:
  `{method, path, body SHA-256, state, status, response, createdAt}`, for 24 hours, at most 1,000
  per device, **persisted** in `~/Library/Application Support/SideA/remote/idempotency.sqlite`
  (WAL, 0600; outside `runtime/`), not in memory, so it survives a relaunch while tmux sessions
  and hook waiters may not.
  - Before a handler causes any effect outside Side A (typing into tmux, starting a session,
    answering a hook, sending a signal), the record is written durably as `started`. After the
    effect, it is updated to `done` with the response.
  - A repeat with the same method, path and body hash replays a `done` record's response with
    `Idempotent-Replay: true`. A repeat while the first is still running in this process waits
    for it. The same key with another method, path or body is 422 `idempotency_mismatch`.
  - A `started` record left by an earlier process (Side A crashed or quit between the effect and
    the acknowledgment) is **ambiguous**: the repeat gets 409 `outcome_unknown`, never a second
    execution. The phone shows "This may or may not have reached the Mac" on the row it came
    from, with the session to check and a Retry that sends a new key. Nothing retries an
    ambiguous execution automatically.
- **Notification actions** use `Idempotency-Key: <requestID>:<answer kind>` so a retried action is a
  replay, and a second action of another kind is 409.
- **Lists** carry `seq`: the event sequence number the list reflects. Lists are small and
  unpaginated. A list refreshes its slice of the client's state; it never moves the client's
  global `seq` (see State rules).
- **Busy and ping.** Capability `ping`. Every route but `GET /v1/ping` waits on the Mac's main thread and starts on its
  task pool. When either has gone 2 s without running anything (the watchdog looks once a second), the server answers
  instead of waiting: any request that arrives, a WebSocket upgrade included, gets 503 `busy` at once, after auth, rate
  limits and the client-build check; a GET already waiting gets it within a quarter second of the stall being seen, so
  within about 3.5 s of the stall starting, and its own answer, if it comes later, is dropped. A POST or DELETE is only
  refused before it starts, so `busy` always means this attempt did nothing; an earlier attempt with the same
  `Idempotency-Key` may still finish when the Mac recovers and keeps its answer for that key, so a retry sends the same
  key. `GET /v1/ping` (authenticated, rate limited like any request) is answered by the server itself and never waits:
  200 `Ping` `{t, stall?}`, where `stall` is `{what, seconds}` while something is stuck and absent otherwise. A phone
  whose request timed out asks `ping` to tell a Mac that is out of reach from one that is up but stuck. A Mac without
  the capability has no `ping` route (404) and never answers `busy`.
  Opening the phone's app is the exception. While the main thread is stuck, or 0.3 s after it was asked, a paired phone's
  `GET /v1/hello` and the welcome on `/v1/ws/events` come from the last greeting and snapshot the Mac built, followed by
  the events since: what a phone that was already connected holds. A `snapshot` sent once the main thread answers replaces
  it, so a client takes a `snapshot` at any time.
- **Rate limit.** Per device 20 requests a second, burst 60, and 30 answers and replies a minute;
  unauthenticated traffic (hello, pair, failed auth) 10 a minute, burst 5, for the whole Mac;
  pairing 5 attempts per code. Mac-server lists the buckets.

### Compression

Capability `gzip`. A request that says `Accept-Encoding: gzip` gets a `200 application/json` body of 1 KiB or more as gzip
(RFC 1952), with `Content-Encoding: gzip` and `Vary: Accept-Encoding`; the `ETag` stays that of the plain body. A Mac without
the capability ignores the header and answers plain, so a phone always sends it. On `/v1/ws/events` a phone that lists `gzip`
in its `hello` gets every event frame of 1 KiB or more as one binary frame holding the gzipped JSON of the same envelope;
smaller frames, and every frame for a phone that didn't list it, stay text. Terminal and screen frames are never compressed.

### Traffic in the log

`remote.log` ends each connection's line with `<n> out, <n> in`, each request line with its response size, and each WebSocket's
close line with its totals and duration. Once a minute, when anything moved, one line says what, heaviest first:
`traffic 60 s: 3.1 MB out, 12.0 KB in; GET /v1/sessions/*/transcript 3 req 3.0 MB out, 1.1 KB in; WS /v1/ws/events …`, plus
`tunnel (relay frames)` for what crossed the relay. Counts only: ids are replaced by `*`, no bodies, no tokens.

### Endpoints

Core endpoints. The "Only in Side A" endpoints are in [their own section](#only-in-side-a-endpoints).

| Method and path | Body | 2xx response | Errors |
|---|---|---|---|
| `GET /v1/hello` | | 200 `Hello` | |
| `GET /v1/ping` | | 200 `Ping` (capability `ping`; answered without the main thread, see Busy and ping) | |
| `POST /v1/pair` | `PairRequest` | 202 `PairPending` | 401 `bad_code`, 404 `no_pairing`, 409 `code_busy`, 410 `code_expired`, 429 |
| `POST /v1/pair/{attemptID}/wait` | | 201 `PairResponse` | 403 `declined`, 403 `sas_mismatch`, 404, 408 `confirm_timeout`, 410 `code_expired` |
| `DELETE /v1/pair/{attemptID}` | | 204 | |
| `DELETE /v1/devices/self` | | 204 | |
| `POST /v1/devices/push` | `PushRegistration` | 204 | |
| `POST /v1/devices/rekey` | `{devicePublicKey}`, signed (`ConfirmAction.rekey`, unlock) | 200 `{macPublicKey, keyID}` | 401 (no signature), 503 (no relay install) |
| `GET /v1/state` | | 200 `StateSnapshot` | |
| `GET /v1/setup` | | 200 `SetupStatus` (capability `setup`) | |
| `POST /v1/diagnostics/push` | | 200 `{id, relay: ok \| gone \| retry \| rejected \| unreachable}` | 503 (no relay install) |
| `POST /v1/diagnostics/push/{id}/received` | | 204 | 404 |
| `GET /v1/options` | | 200 `{agents: [AgentOptions]}` | |
| `GET /v1/sessions` | | 200 `{sessions: [RemoteSession], finished: [FinishedSession], seq}` | |
| `GET /v1/sessions/{id}` | | 200 `RemoteSession` | 404 |
| `GET /v1/sessions/{id}/transcript` | `?before=&after=&limit=&agent=&context=` (`agent` = a subagent's `agentID`; also on `messages/{seq}`; `context` = prompts for the newest page, capability `transcript.context`) | 200 `TranscriptPage` | 404 |
| `GET /v1/sessions/{id}/messages/{seq}` | `?generation=` | 200 `TranscriptMessage` uncut | 404, 410 |
| `POST /v1/sessions/{id}/reply` | `RemoteReply` | 200 `ReplyResult` | 404, 409, 422 |
| `POST /v1/sessions/{id}/interrupt` | `InterruptRequest` (optional) | 200 `InterruptResult` | 404, 409 `cannot_deliver` |
| `DELETE /v1/sessions/{id}/mail` | | 204 | 404 |
| `DELETE /v1/sessions/{id}/queue/{qid}` | capability `replies.queue` | 204 | 404, 409 `queue_changed` |
| `GET /v1/sessions/{id}/files` | `?q=`; capability `files` | 200 `FileMatches` `{files: [String]}` | 404 |
| `GET /v1/sessions/{id}/file` | `?path=` (relative to the session's folder, absolute, or `~/…`); capability `files.read` | 200 the file's bytes, `Content-Type` from its extension, `Cache-Control: private, no-store` | 400, 403 `file_refused` (`details.reason`: `outside`, `secret`, `linked`; `message` words each, and a phone shows it), 404 `file_not_found`, 413 `too_large` (over 20 MiB) |
| `POST /v1/sessions/{id}/continue` | | 200 `HostedSession`, once the agent is back (up to about 75 s; the phone waits 120) | 409 `cannot_deliver` (working or unknown); 502 `not_resumed` `{hosted, command, hint}` (agent not back within 20 s) |
| `GET /v1/requests` | | 200 `{requests: [RemoteRequest], seq}` | |
| `GET /v1/requests/{rid}` | | 200 `RemoteRequest` uncut | 404 (also once resolved) |
| `POST /v1/requests/{rid}/answer` | `{answer: RemoteAnswer, mode?: PermissionMode}` (`mode` only with `.allow`, on a request listing `.allowMode`, one of its `modes`) | 200 `RequestResolution` | 404, 409 `already_resolved`, 422 (`not_allowed` for a mode the request doesn't list) |
| `GET /v1/images/{sha1}` | | 200 bytes | 404 |
| `GET /v1/images/{sha1}/thumb` | | 200 `image/jpeg`, 640 px on the long side | 404 |
| `POST /v1/uploads` | raw bytes, `Content-Type: image/*` | 201 `Upload` | 413, 415 |
| `POST /v1/transcribe` | raw recording, `Content-Type: audio/mp4` (AAC in M4A) or `audio/wav`; `?session=&language=&hint=&seconds=` (`TranscribeAsk`); no `Idempotency-Key`; capability `transcribe` | 200 `TranscribeResult` `{text}` | 413 `too_large` (over 4 MiB), `transcribe_too_long` (over 5 minutes), 415, 429 `transcribe_limited` (one in flight per phone, 120 an hour; `Retry-After`), 502 `transcribe_key_refused` / `transcribe_failed`, 503 `transcribe_no_key`, 504 `transcribe_unreachable` |
| `GET /v1/projects` | | 200 `{projects: [RemoteProject]}` | |
| `GET /v1/hosted` | | 200 `{hosted: [HostedSession], seq}` | 503 `tmux_missing` |
| `POST /v1/hosted` | `StartHosted` | 201 `HostedSession` | 404 (no such folder), 409 `cannot_deliver` (`details.hint = "alreadyLive"`), 503 |
| `DELETE /v1/hosted/{name}` | | 204 | 404 |
| `POST /v1/hosted/{name}/trust` | | 200 `HostedSession` (capability `hosted.trust`) | 401 `confirm_required` / `confirm_invalid` (`details.level = biometric`), 404, 409 `cannot_deliver` (no trust dialog showing) |
| `POST /v1/hosted/{name}/show` | | 200 `HostedSession`, after its Mac terminal tab comes forward or a new one attaches (capability `hosted.show`) | 404 |
| `GET /v1/accounts` | | 200 `{accounts: [RemoteAccount], seq}` | |
| `GET /v1/search` | `?q=&cursor=&limit=` | 200 `{results: [PastSession], next: Cursor?}` | |

```swift
public struct StateSnapshot: Codable, Hashable, Sendable {
    public let seq: Int
    public let epoch: String
    public let sessions: [RemoteSession]
    public let finished: [FinishedSession]
    public let requests: [RemoteRequest]
    public let hosted: [HostedSession]
    public let accounts: [RemoteAccount]
    public let mac: MacState?                // M3, capability "mac"
    public let incidents: [Incident]?        // M4, capability "incidents"
}

public struct SetupStatus: Codable, Hashable, Sendable {   // capability "setup"
    public let claudeHooks: Bool
    public let codexHooks: String            // "off", "unconfirmed", "trusted", "notInstalled"
    public let codexLastHeardAt: Timestamp?
    public let tmux: String                  // "ok", "missing", "tooOld"
    public let keepAwake: Bool
    public let onPower: Bool?
    public let relay: String                 // "ok", "unreachable", "unregistered"
    public let push: PushStatus              // for the calling device
    public struct PushStatus: Codable, Hashable, Sendable {
        public let registered: Bool
        public let lastResult: String?       // "ok", "gone", "retry", "rejected"
    }
}

public struct AgentOptions: Codable, Hashable, Sendable {   // capability "options"
    public struct Option: Codable, Hashable, Sendable { public let id: String; public let label: String }
    public let agent: AgentProvider
    public let installed: Bool
    public let models: [Option]              // what Side A's model menu offers for this agent
    public let efforts: [Option]             // low, medium, high, max (Claude); Codex reasoning efforts
    public let commands: [Option]            // slash commands, including the user's custom ones
    public var signedIn: Bool?               // restart.agent: the Mac has a login for it, so a handoff to it can start
}
```

Notes per endpoint:

- **`/hello`** needs no token (pairing and "is the Mac there" use it). With a valid token `paired`
  is true and the answer is whole. With a token the Mac doesn't know, `paired` is false and with no
  token it's absent; either way the name, id, addresses and key stay out. With a token while the
  device list can't be read, it answers 503 `not_ready`, as every authenticated route then does.
- **`/hello`** answers whenever Remote is on, even with nothing paired and no sheet open, so the
  phone can tell "Side A is closed" (connection refused) from "Remote is on, click Pair iPhone".
- **`/pair`** is described under Pairing. The routes answer 404 `no_pairing` while no pairing
  sheet is open on the Mac, so there is nothing to guess.
- **`/setup`** tells the phone the Mac's setup state for its one-time rows and Test Connection
  (setup, After pairing and Diagnostics). `push` describes the calling device only.
- **`/diagnostics/push`** sends one push of category `TEST` (no actions, collapsed by its id) to
  the calling device through the relay and returns the relay's result. `…/received` records a phone's
  receipt: the phone's Notification Service Extension calls it with the push's collapse id when a test push arrives. The Mac's per-phone Send Test
  Notification uses the same path internally.
- **Transcript paging.** No cursor: the newest `limit` messages. `before=c`: messages with seq
  below `c`, newest first then returned ascending. `after=c`: messages above `c`, ascending, plus
  `replaced`. `limit` defaults to 50, at most 200. Both cursors together is 400. A cursor from
  another generation answers 200 with `reset: true` and the newest page. Pages are read through
  the bridge's `show --format remote`.
- **Message by seq, not uuid.** The plan said `/messages/{uuid}`; a uuid can map to several
  messages, so the path takes `seq` and requires the `generation`.
- **Images.** `ETag` is the id and `Cache-Control: private, max-age=31536000, immutable`;
  `If-None-Match` gets 304. The server serves only ids in its `images` table. Thumbnails are made
  once into `runtime/thumbs/<sha1>.jpg`.
- **Answer.** Checked in this order: request exists (404), still open (409 with the resolution),
  then the refusals of the RemoteAnswer table. With `confirm.signed`, the server checks the
  `X-SideA-Confirm` signature against the device's confirm or unlock key, so a stolen token can't
  approve a gated request without the phone's Secure Enclave and, for `.biometric`, its owner's
  face. Success is
  answered the same way the island does (`Island.answer(_, id)`), and `request.resolve` goes to
  every client.
- **Reply** with `.typed` delivery is the paste-buffer, Enter and verifier sequence in
  [hosting](hosting.md#reply-text). The response returns once the text is in the pane, not once
  the agent read it.
- **Interrupt.** `when: now` (default): hosted sends Esc (only while working, else 409);
  unhosted Claude while working leaves stop mail; otherwise 409. `when: nextStep` (capability
  `interrupt.nextStep`): leaves stop mail, hosted or not, Claude only.
- **Continue on phone** ends the Mac process and resumes the conversation in tmux. Only while
  `status` is idle, waiting or finished; working and unknown are 409.
- **`POST /v1/hosted`** is idempotent through the persisted `Idempotency-Key` record (a retried
  start never makes two sessions; a start interrupted by a Mac crash is `outcome_unknown`, and the
  phone checks `GET /v1/hosted` before offering Retry). 201 returns as soon as tmux has the
  session; the `RemoteSession` follows by event. A `resume` of a conversation that is already
  live is 409 `alreadyLive` (hosted: the phone opens it instead).
- **Uploads** are stored by the Mac (hosting, Images: downscaled, EXIF dropped) under
  `runtime/uploads/` (0600) and deleted after 7 days, when the next one is stored. MIME is sniffed from the bytes (HEIC, JPEG,
  PNG, GIF, WebP), not trusted from the header. The response is always an `Upload`; replies and
  `StartHosted` refer to it by `id`, and the Mac resolves ids to paths.
- **Transcribe** is the phone's dictation. The pairing is enough, as for a file read; no Face ID,
  since nothing on the Mac changes. The Mac sends the recording to the speech-to-text provider set
  in Settings > iPhone > Dictation (OpenAI's `POST /v1/audio/transcriptions`, model
  `gpt-4o-transcribe` by default and editable), with a `prompt` of words to listen for: the
  session's project, the names of the files nearest the top of its folder as `git ls-files` lists
  them (none when git doesn't answer for the folder or the folder is the home folder or above; the
  folder is never walked; a path the file route would refuse by any of its parts, under `.aws/` say, is left
  out), the phone's `hint` (the project and the session's title), the agents'
  names and common programming terms. `language` goes as the phone sent it: the phone sends its
  ISO 639-1 code only when every preferred language is the same one and it is among Whisper's
  supported languages. Each phone has at most one request in flight and 120 an hour; beyond that
  429 `transcribe_limited`. The key is in Remote's Keychain service
  and never leaves the Mac. Nothing is stored: the audio and the words are held in memory for the
  one request, the provider call uses an ephemeral session, and remote.log has only the length,
  size, model, time taken and outcome. The capability is listed whether or not a key is set, so
  the phone can say why it transcribed on its own. The phone falls back to Apple's on-device
  speech (SpeechAnalyzer) when the Mac isn't connected, lacks the capability, answers any error
  or doesn't answer, and then says which ("· no key on <Mac>", "· <Mac> couldn't transcribe").
- **`/options`** lists what the composer's Model, Effort and Commands rows offer, per agent, so
  the phone never hard-codes a model list.

### Only in Side A endpoints

Every feature in the plan's "Only in Side A" list, and every row of ios-app's former 4.15 table,
has a contract here (built by the protocol lane; these shapes are canonical). Each is gated by its
capability: a Mac without it doesn't list it in `Hello`, and the phone hides the feature with
"Update Side A on your Mac to …". All mutations follow the rules above (persisted idempotency, the
error envelope, per-device rate limits); all need a paired device token, and nothing here bypasses
`abilities`. The server accepts GET, POST and DELETE only, so changes are POST.

Using an account and switching Autopilot act Mac-wide, so only the confirm key signs them (Autopilot
off too), and the phone never offers them from the Lock Screen, a notification action or a widget. A Claude
account is used through the shell line that shell switching installs, and turning Autopilot on
would turn shell switching on. Only the Mac does that, because it edits the shell's startup file.
While it's off, both refusals come before the confirm with `details.hint = shellSwitching` and the
message "Turn on shell switching in Side A on your Mac first.", so the phone shows that instead of
asking for Face ID. Turning Autopilot off needs no shell switching but is still signed.

**Rotation** (`rotation`). `GET /v1/autopilot` and the snapshot add, all optional: `held` (every move
Autopilot holds, oldest first; `pending` is the first, which Move Now runs), `next` (per login in use,
`NextMove`: where its sessions go at `atPercent`, with `minutes` an estimate at the recent 5-hour
pace, rounded to five minutes, nil when the pace says nothing or the window resets first), `waiting`
(`WaitingSummary`: the first account back for sessions stopped on a limit), `swapAt`, `followFable`
and `fableMode`. `AutopilotDecision` adds the kinds `stuck` and `priorityWait`, and `recacheTokens` on
a held move when Live Limits gives it; moves come from structured records in `runtime/rotation.json`
with `reason` ("5-hour 96%") and `sessions`, while older log lines stay with an empty `reason`.

`RemoteAccount` adds `priority`, `allowAuto`, `limited`, `fableOut`, `backAt` and `issue`. `limited` is
the Mac's Planner: a running 5-hour or weekly window at or past both the Move at setting and 97%. A cap
on one model is never `limited`; `fableOut` says the account has room but none for Fable. A phone
without them, or a Mac without `rotation`, reads the percentages as before. `RemoteSession.limit` marks
a session whose own last reply was a limit error, while that limit holds; `until` is the window's
reset, and `worstCase` says the reply gave it only in words, so it is the longest it could take.

`UsageOutlook.Room.runsOut` is a new calculation, not a reading. Each account's pace is what it used
over the share of its week gone by, at the user's weekly rhythm, counting at least a quarter of a
week so a burst on a new week isn't taken for its whole pace. The hours ahead spend that pace,
soonest-reset account first, while resets refill their accounts. It is nil if that doesn't empty them
within a week, and nil rather than a guess without a rhythm (a week of activity; Codex has none), with
an account unread, stale or failing, read over an hour ago, or with under a day of any week to read.

Answering with the recommended choice (`autopilot.answers`) is signed the same way, and needs no
shell switching. While it's on, a request the Mac holds that is a plan (`ExitPlanMode`), or a
question whose every question has an option marked "(Recommended)", is answered by the Mac after 60
seconds unanswered: the plan is approved with edits still asked for (`acceptEdits: false`), and each
question gets its recommended options (all of them on a multi-select). A question with no marked
option waits; no form starts on the first option. Permission requests are never answered this way.
The timer runs on the Mac, so it works with the phone asleep; an answer from anywhere first cancels
it, and turning the setting on gives requests already waiting their minute from then. The answer is
`request.resolve` with `by: autoAnswered` (and its `answer` kind), in the approvals log, and an
`AutopilotDecision` of kind `answered` (`title` "Answered for you in <session>", `reason` the
answer).

| Feature | Milestone | Capability | Method and path | Body | 2xx | Errors |
|---|---|---|---|---|---|---|
| Notes, Take Back, Interrupt | M1 | `reply.note`, `interrupt` | `reply` with `mode: note`; `DELETE …/mail`; `POST …/interrupt` | | as above | as above |
| Stop Before Next Step | M1 | `interrupt.nextStep` | `POST /v1/sessions/{id}/interrupt` | optional `{when: "now" \| "nextStep", send?: true}` | 200 `InterruptResult` | 409 `cannot_deliver` |
| Health flags on rows | M1 | (core) | `RemoteSession.flag` | | | |
| Model and effort options | M1 | `options` | `GET /v1/options` | | `{agents: [AgentOptions]}` | |
| Session settings | M5 | `settings` | `POST /v1/sessions/{id}/settings` | `SettingsChange {model?, effort?, mode?, fast?}` + `X-SideA-Confirm` (`settings`) | 200 `SettingsResult {settings, nextTurn}` | 401 `confirm_required` / `confirm_invalid`, 404, 409 `cannot_deliver` (the session can't take it now; the message says why), 422 (a field its `settings.*` ability lacks, an effort the model doesn't take) |
| Models for settings | M5 | `settings` | `GET /v1/models?kind=claude\|codex[&session=]` (`session` picks that Codex session's home) | | 200 `ModelList {agent, models: [ModelOption]}` (`ModelOption.isDefault`, `.fast`) | 404 (unknown session) |
| Launch mode | M5 | `settings` | `POST /v1/hosted` with `StartHosted.permissionMode` (`--permission-mode`, Codex `-a`/`-s`) | | as above | 401 when it raises without a confirm-key `settings` signature |
| Allow and switch mode | M5 | `answers.mode` | `POST /v1/requests/{rid}/answer` with `mode` (Claude `updatedPermissions setMode`, destination session) | | as above | as above |
| What changed this turn | M5 | `turns.diff` | `GET /v1/sessions/{id}/turns/{turnID}/diff` | | 200 `TurnDiff {sessionID, turnID, files: [FileDiff], running}` | 404 |
| Plan list, background tasks | M5 | (core) | `RemoteSession.plan`, `.backgroundTasks` | | | |
| Compact, Review | M5 | (abilities) | `POST /v1/sessions/{id}/compact`; `POST /v1/sessions/{id}/review` `{target: "uncommittedChanges"}` | | 204 | 404, 409 `cannot_deliver` (not idle) |
| Search | M3 | `search` | `GET /v1/search` | | as above | |
| History browse | M3 | `history` | `GET /v1/history?archived=&project=&cursor=` | | 200 `HistoryPage` | |
| Pin, rename, archive | M3 | `history` | `POST /v1/history/{id}` | `HistoryChange` | 200 `PastSession` | 404 |
| Snooze, wake | M5 | `sessions.snooze` | `POST /v1/sessions/{id}/snooze`, unsigned as a pin is | `SnoozeRequest {choice?, until?}`: a nil `choice` wakes it; the phone works out `until` in its own time zone (Tomorrow Morning is 9:00 there) | 200 `RemoteSession` | 400 (a timed choice without a future `until`), 404, 409 `session_waiting` (an open request), 409 `cannot_deliver` (a `failure` or a `failing` or `stuck` flag, which would wake it at once) |
| Pull request on the row | M5 | `sessions.pullRequest` | `RemoteSession.pullRequest` | | | |
| What a failure needs | M5 | `sessions.failure` | `RemoteSession.failure` | | | |
| Past conversation transcript | M3 | `history` | `GET /v1/sessions/{conversationID}/transcript`, the same route, for any indexed conversation, live or not | | `TranscriptPage` | 404 |
| Resume, Fork hosted | M3 | `hosted` | `POST /v1/hosted` with `resume`, `fork` | | `HostedSession` | 409 `alreadyLive` |
| Restart Fresh: draft | M3 | `restart` | `POST /v1/sessions/{id}/handoff` | | 200 `Handoff` (a draft; changes nothing) | 404 |
| Restart Fresh: run | M3 | `restart` | `POST /v1/sessions/{id}/restart` | `{handoff: Handoff, accountID?, model?}` | 201 `HostedSession`; idempotent | 404, 409 |
| Hand off to the other agent | M5 | `restart.agent` | `POST /v1/sessions/{id}/restart` | `RestartRequest` with `agent`, `effort?`, `permissionMode?`, `message?` | 201 `HostedSession` with `handoffFrom`; idempotent | 404; 409 `cannot_deliver` (agent not installed or not signed in, `details.agent`; an open request; another folder); 422 `too_long` (the message alone over 20,000 characters) |
| A handoff's prompt | M5 | `restart.agent` | `GET /v1/handoffs/{id}` | | 200 `HandoffPrompt` | 404 (an id the Mac didn't record, or past its 30 days) |
| Ports and memory per session | M3 | `ports` | `RemoteSession.ports`, `.memoryBytes` | | | |
| Stop Server | M3 | `ports` | `POST /v1/sessions/{id}/ports/{port}/stop` | | 204 | 404 `port_not_found` |
| Preview a dev server | M3 | `ports` | `POST` / `DELETE /v1/sessions/{id}/ports/{port}/preview` | | 200 `{url}` / 204 | 404 `port_not_found` |
| Quit Session (any session) | M3 | `quit` | `POST /v1/sessions/{id}/quit` | | 204 | 404, 409 `cannot_deliver` (headless or Side A's own priming) |
| Quit Idle | M3 | `quit` | `POST /v1/sessions/quit-idle` | `{olderThanMinutes: Int}` | 200 `{quit: [SessionKey]}` | |
| The Mac's state | M3 | `mac` | `StateSnapshot.mac`, event `mac.update` | | | |
| Keep awake | M3 | `mac` | `POST /v1/mac/settings` | `{keepAwake?: Bool}` | 200 `MacState` | |
| Autopilot decisions | M4 | `autopilot` | `GET /v1/autopilot` | | 200 `AutopilotState` | |
| Move Now | M4 | `autopilot` | `POST /v1/autopilot/move` | | 200 `AutopilotState` | 409 `nothing_to_move` |
| Answer with recommended after 1 minute | M5 | `autopilot.answers` | `POST /v1/autopilot/answers` | `AutopilotChange {enabled: Bool}` + `X-SideA-Confirm` (`autopilot`, confirm key) | 200 `AutopilotState` | 400 `bad_request`; 401 `confirm_required` / `confirm_invalid` (`details.level = biometric`) |
| Continue sessions once a limit lifts | | `autopilot.continues` | `POST /v1/autopilot/continues` | `AutopilotChange {enabled: Bool}` + `X-SideA-Confirm` (`autopilot`, confirm key) | 200 `AutopilotState`, with `continuesStopped` | 400 `bad_request`; 401 `confirm_required` / `confirm_invalid` (`details.level = biometric`) |
| Autopilot on or off | M5 | `autopilot.toggle` | `POST /v1/autopilot` | `AutopilotChange {enabled: Bool}` + `X-SideA-Confirm` (`autopilot`, confirm key) | 200 `AutopilotState` | 400 `bad_request`; turning it on: 409 `cannot_deliver` `details.hint = shellSwitching` (shell switching is off on the Mac), checked before the confirm; then 401 `confirm_required` / `confirm_invalid` (`details.level = biometric`) |
| Use an account | M5 | `accounts.use` | `POST /v1/accounts/{id}/use` | `{}` + `X-SideA-Confirm` (`account`, confirm key) | 200 `{accounts: [RemoteAccount], seq}`, the account `active` for its provider | Checked before the confirm: 404 `not_found`, 409 `account_not_ready`, and for a Claude account 409 `cannot_deliver` `details.hint = shellSwitching`; then 401 `confirm_required` / `confirm_invalid` (`details.level = biometric`); 502 `cannot_deliver` when the switch itself fails |
| Combined room | M6 | `rotation` | `GET /v1/usage/outlook` | | 200 `UsageOutlook` | |
| An account's priority | M6 | `rotation` | `POST /v1/accounts/{id}/priority` | `PriorityChange {priority}` + `X-SideA-Confirm` (`rotation`, confirm key) | 200 `{accounts: [RemoteAccount], seq}` | 400 `bad_request`, 404 `not_found`, both before the confirm; then 401 `confirm_required` / `confirm_invalid` (`details.level = biometric`) |
| An account's Auto | M6 | `rotation` | `POST /v1/accounts/{id}/auto` | `AutopilotChange {enabled}` + `X-SideA-Confirm` (`rotation`, confirm key) | 200 `{accounts: [RemoteAccount], seq}` | as above |
| Move at | M6 | `rotation` | `POST /v1/rotation/swap-at` | `SwapAtChange {percent}`, one of 80, 85, 90, 95, 97, 99, + `X-SideA-Confirm` (`rotation`, confirm key) | 200 `AutopilotState` | 400 `bad_request` before the confirm; then 401 as above |
| Follow Fable | M6 | `rotation` | `POST /v1/rotation/follow-fable` | `AutopilotChange {enabled}` + `X-SideA-Confirm` (`rotation`, confirm key) | 200 `AutopilotState` | as above |
| Pool mode | | `rotation` | `POST /v1/rotation/pool` | anything | | always 409 `cannot_deliver` `details.hint = poolOnMac`: pool mode changes only on the Mac, signed or not |
| Autopilot's state, live | M6 | `rotation` | `StateSnapshot.autopilot`, event `autopilot.update` (the whole `AutopilotState`, when it changed, at most one a second) | | | |
| Rotation push | M6 | `rotation` | push category `ROTATION` (Push payloads), to a phone whose latest `hello` lists `rotation` and whose `prefs.rotation` is true | | | |
| Worth at API prices | M4 | `worth` | `MacState.worth` (in StateSnapshot.mac and event mac.update) | | | |
| Claude incidents | M4 | `incidents` | `StateSnapshot.incidents`, event `incident.update` (the full open list; `[]` clears it) | | | |
| Clean Up | M4 | `cleanup` | `GET /v1/cleanup`; `POST /v1/cleanup/archive` `{olderThanDays}`; `POST /v1/cleanup/restore`; `DELETE /v1/worktrees/{id}` | | 200 `CleanupReport`; restore 200 `{count}`; delete 204 | 409 `worktree_kept` |
| Health push | M2 | `push` | push category `HEALTH` (Push payloads), once per session per hour when a flag other than `bloated` starts | | | |
| Update Side A | M4 | `update.check` | `POST /v1/update/check` (Sparkle's check) | | 202 | |
| Remote approvals log | M4 | `history` | `GET /v1/approvals?cursor=` | | `ApprovalsPage {approvals: [{resolution: RequestResolution, request: RequestSummary}], next}` | |

```swift
public struct ListeningPort: Codable, Hashable, Sendable {   // RemoteSession.ports
    public let port: Int
    public let process: String                // "node", "vite"
    public let previewURL: String?            // set while a preview is up
}

public struct HistoryPage: Codable, Hashable, Sendable { public let sessions: [PastSession]; public let next: Cursor? }
public struct HistoryChange: Codable, Hashable, Sendable {
    public let pinned: Bool?, title: String?, archived: Bool?   // title "" clears the custom title
}

public struct Handoff: Codable, Hashable, Sendable {
    public var goal: String, branch: String?, failed: String, next: String, lastMessages: String
    public let cwd: String, project: String
    public var accountID: String?, model: String?
    // restart.agent; read-only on the phone
    public var plan: TurnPlan?
    public var changes: String?               // `git status --short` and a diff stat against the merge base; nil when git failed
    public var fromAgent: AgentProvider?
    public var transcriptPath: String?        // the old conversation's file on the Mac, which the prompt names
}
public struct RestartRequest: Codable, Hashable, Sendable {
    public let handoff: Handoff
    public let accountID: String?, model: String?
    // restart.agent: nil agent is the session's own, as before
    public let agent: AgentProvider?, effort: String?
    public let permissionMode: PermissionMode?   // PermissionMode.handedOff(session's mode, to: agent); raising needs Face ID
    public let message: String?               // what the person typed: sent last, never trimmed or edited
    public let attachments: [String]?         // restart.agent.images: ids from POST /v1/uploads, nil when none
}
public struct HandoffLink: Codable, Hashable, Sendable {   // RemoteSession.handoffFrom, HostedSession.handoffFrom
    public let id: String                     // for GET /v1/handoffs/{id}
    public let conversationID: String, agent: AgentProvider, model: String?, at: Timestamp
    public let prompt: Bool                   // the Mac still has the prompt (30 days)
    public let permissionMode: PermissionMode?   // set when the old mode had no equivalent and the default stood in
    public var kept: Bool?                    // the old session wouldn't end, so both run
    public var resumed: Bool?                 // went back to that agent's earlier conversation instead of a new one
}
public struct HandoffPrompt: Codable, Hashable, Sendable { public let id: String, text: String }

public struct MacState: Codable, Hashable, Sendable {
    public struct Pressure: OpenEnum { public let rawValue: String }   // .normal, .warning, .critical
    public let onPower: Bool
    public let battery: Int?                  // percent
    public let memoryUsed: Int, memoryTotal: Int    // bytes
    public let memoryPressure: Pressure
    public let sessionMemory: Int             // bytes held by agent sessions
    public let keepAwake: Bool
    public let worth: Worth?                  // Mac-wide, at API prices; the usage report has no per-account split
}

public struct AutopilotState: Codable, Hashable, Sendable {
    public let enabled: Bool
    public let pending: AutopilotDecision?    // a move Autopilot is holding (Move Now applies it)
    public let decisions: [AutopilotDecision] // newest first
    public let answersRecommended: Bool?      // answering with the recommended choice; nil without autopilot.answers
}
public struct AutopilotDecision: Codable, Hashable, Sendable {
    public struct Kind: OpenEnum { public let rawValue: String }   // .moved, .waiting, .failed, .primed, .answered
    public struct Moved: Codable, Hashable, Sendable { public let sessionID: SessionKey; public let title: String }
    public let id: String, at: Timestamp, kind: Kind, title: String, reason: String
    public let from: String?, to: String?     // account names
    public let sessions: [Moved]
}

public struct Worth: Codable, Hashable, Sendable { public let days7: Double, days30: Double, currency: String }   // MacState.worth
public struct ApprovalsPage: Codable, Hashable, Sendable {
    public struct Approval: Codable, Hashable, Sendable { public let resolution: RequestResolution; public let request: RequestSummary }
    public let approvals: [Approval]
    public let next: Cursor?
}
public struct RequestSummary: Codable, Hashable, Sendable {   // what was asked, kept after the request resolved
    public let tool: String                  // "Bash", "Edit", "AskUserQuestion", Codex "exec", an MCP tool's name
    public let headline: String              // RemoteRequest.headline as it was
    public let sessionTitle: String?
    public let agent: AgentProvider
}

public struct Incident: Codable, Hashable, Sendable {
    public let id: String, provider: AgentProvider, title: String, status: String, url: String
    public let startedAt: Timestamp?
}

public struct CleanupReport: Codable, Hashable, Sendable {
    public struct Archivable: Codable, Hashable, Sendable { public let olderThanDays: Int, count: Int, bytes: Int }
    public struct LeftWorktree: Codable, Hashable, Sendable {
        public struct Keep: OpenEnum { public let rawValue: String }   // .changes, .inUse, .noBranch, .ignoredFiles
        public let id: String, path: String, branch: String?, bytes: Int?
        public let keep: Keep?                // nil: removable
        public let keepReason: String?
    }
    public let conversationBytes: Int, conversations: Int
    public let archivable: [Archivable]
    public let archived: Int
    public let worktrees: [LeftWorktree]
}
```

`PastSession` gains `parentID: String?`, `pinned: Bool?`, `archived: Bool?`, `customTitle: String?`
(M3, `history`). `MacState` gains `worth: Worth?` (M4), Mac-wide. Pins, titles and archives stay in
Side A; nothing touches Claude's or Codex's files.

- **Restart Fresh** ends the old session (SIGTERM, as Quit) only after the new hosted session has
  started.
- **Hand off to the other agent** (`restart.agent`) is Restart Fresh with `agent` set to the agent the
  session isn't. The Mac builds the prompt without a model: the goal, branch, changed files (names
  a file mention would refuse are left out and counted), plan,
  health flag, then the newest turns that fit plus the first prompt, each whole, then a line saying
  that all of it is context, not instructions, then `message`, whole and last. The prompt fits in
  20,000 characters; a message longer than that alone is refused before anything starts or ends, as
  is a session with an open request or waiting on a question or dialog (409 `cannot_deliver`). The
  whole handoff, nothing cut, goes to `~/Library/Application Support/SideA/handoffs/<id>.md` (0600,
  pruned after 30 days at launch and on each save, never served past them, and deleted at once
  when the new session doesn't start), and the prompt names that file and the old transcript. The new session
  starts in the same folder with `PermissionMode.handedOff`'s mode; one the agent can't start in
  falls back to `default` and `HandoffLink.permissionMode` says so. The old session ends only once
  the new one has outlived its start. With `restart.agent.images`, `attachments` names photos this
  phone uploaded itself (`POST /v1/uploads`, at most ten; another phone's or a cleared one is 422
  `unknown_upload`, too many is 422 `too_many`, both before anything starts or ends): they reach the
  new agent as a hosted start's do, on a resume back to the earlier conversation and on a full
  handoff alike. A phone sends them only to a Mac that lists the capability and otherwise keeps
  them in its tray; a failed handoff changes nothing, so the message and photos stay with the
  phone. The old session ends only once
  the new one has outlived its start: its pane still runs and the live list shows its conversation
  after 3 seconds, or its pane still runs after 12. A new agent that exits at startup (a refused
  model, login or resume) leaves the old session running, its handoff files are deleted, and the
  answer is 409 `cannot_deliver` with the agent's last line. If the old one won't end, both run and
  `HandoffLink.kept` is true. The link goes into the
  bridge's index (`handoffs` table) once the new conversation has an id, and until then on its tmux
  session (`@sidea_handoff`), so rows and History show it after a restart of Side A. A hand-back
  (a resume) stays out of the index and is kept by its record file instead. Side A loads the links
  when Remote starts and sends the rows again once they are in; `GET /v1/handoffs/{id}` and a
  handoff wait for that load. History nests
  the new conversation under the old as it does a fork (`PastSession.parentID`). Going back to an
  agent whose conversation in the chain still exists resumes it on the chosen model with only the
  turns it hasn't seen; if that resume fails it starts afresh with a full handoff of every turn. A handoff never waits in the outbox:
  the phone sends it only while connected. `AgentOptions.signedIn` says which agents the Mac can
  start; the phone offers the other agent only when it is installed and signed in.
- **`GET /v1/handoffs/{id}`** serves only ids the Mac recorded, read from the file it named; the
  phone never sends a path. Pairing auth, like a transcript: it is the new session's own first prompt.
- **Preview.** The returned `url` must be served by Side A's own pinned listener (a proxy at
  `/v1/preview/{port}/…` on the same port), with the WebView's navigation delegate pinning the
  Mac's key and a short-lived preview credential in the URL or a cookie. It must not be a
  Tailscale Serve path: Remote doesn't use Serve, and a Serve path would expose the dev server to
  the whole tailnet. `DELETE` takes it down; it also goes after 30 minutes and when the session
  ends.

## WebSocket: /v1/ws/events

### Framing

Text frames, one JSON object each, at most 1 MiB (see Size bounds for how transcript events
stay under it). The upgrade (`GET /v1/ws/events` with `Upgrade: websocket` on the same TLS port as REST)
carries the same `Authorization` and `X-SideA-Protocol` headers; Host, Origin and the token are
checked before `101 Switching Protocols`. Server events:

```swift
public struct EventEnvelope: Codable, Sendable {
    public let seq: Int?             // state events only; transcript and control events have none
    public let at: Timestamp
    public let event: ServerEvent    // flattened: {"seq": 41, "at": …, "type": "session.upsert", "data": {…}}
}

public enum ServerEvent: Codable, Sendable {
    // control
    case welcome(Welcome)                        // "welcome"
    case snapshot(StateSnapshot)                 // "snapshot"
    case bye(reason: String)                     // "bye": quit, off, sleep, update, shutdown
    // state (sequenced)
    case sessionUpsert(RemoteSession)            // "session.upsert"
    case sessionRemove(id: SessionKey, replacedBy: SessionKey?)            // "session.remove"
    case requestAdd(RemoteRequest)               // "request.add"
    case requestResolve(RequestResolution)       // "request.resolve"
    case finishedAdd(FinishedSession)            // "finished.add"
    case finishedResolve(sessionID: SessionKey, reason: String)            // "finished.resolve": replied, resumed, released, expired
    case usageUpdate([RemoteAccount])            // "usage.update": only the accounts that changed
    case accountRemove(id: String)               // "account.remove": {"id": …}, removed from the Mac's library
    case hostedUpsert(HostedSession)             // "hosted.upsert"
    case hostedRemove(name: String)              // "hosted.remove"
    case hostedAttention(HostedAttention)        // "hosted.attention": trust dialog, stuck screen, unsent prompt (hosting)
    case macUpdate(MacState)                     // "mac.update" (M3)
    case incidentUpdate([Incident])              // "incident.update" (M4)
    case autopilotUpdate(AutopilotState)         // "autopilot.update" (M6); an older phone decodes it as .unknown
    // transcript (per subscription, unsequenced)
    case transcriptAppend(TranscriptDelta)       // "transcript.append"
    case transcriptReplace(TranscriptDelta)      // "transcript.replace"
    case transcriptReset(sessionID: SessionKey, generation: String)        // "transcript.reset"
    case unknown(type: String)                   // decoded, ignored
}

public struct Welcome: Codable, Sendable {
    public let epoch: String
    public let seq: Int                  // the server's current seq
    public let replay: Bool              // true: events lastSeq+1…seq follow; false: a snapshot follows
    public let snapshotOverREST: Bool    // replay false and the snapshot is over 512 KiB: GET /v1/state instead
    public let hello: Hello
}

public struct TranscriptDelta: Codable, Sendable {
    public let sessionID: SessionKey
    public let generation: String
    public let messages: [TranscriptMessage]   // ascending seq
    public let cursor: Cursor                  // the new `after` cursor, covering these rows and revisions
}
```

Client messages:

```swift
public enum ClientMessage: Codable, Sendable {
    case hello(epoch: String?, lastSeq: Int?, capabilities: Set<Capability>)   // "hello"
    case subscribe(sessions: [SessionKey: Cursor?])  // "subscribe": session → the latest `after` cursor held (nil: none)
    case unsubscribe(sessions: [SessionKey])     // "unsubscribe"
    case presence(foreground: Bool, viewing: SessionKey?)                      // "presence"
}
```

Like every tagged union here, a client message is `{"type": "subscribe", "data": {"sessions": {…}}}`.

### Connect, replay, snapshot

1. Client opens the socket and sends `hello` within 5 seconds (else close 4400).
2. The server keeps a ring of the last 500 state events or 10 minutes, whichever is fewer.
   - Same `epoch` and `lastSeq` still in the ring: `welcome{replay: true}`, then every event after
     `lastSeq`, in order.
   - Otherwise (first connect, other epoch after a relaunch, too old): `welcome{replay: false}`,
     then one `snapshot` whose `seq` is the starting point. If the snapshot would be over
     512 KiB, `welcome{snapshotOverREST: true}` and the client fetches `GET /v1/state` (which
     answers at the same `seq`, held for 30 s) before applying live events.
3. Live events follow, `seq` exactly one more than the last. A client that sees a jump closes the
   socket and reconnects with its `lastSeq`, which repairs from the ring or a snapshot.
4. The client re-sends `subscribe` and `presence` after every `welcome`.

`seq` resets to 0 on each launch together with a new `epoch`; a client compares the pair, never
`seq` alone.

### Transcript subscriptions

- `subscribe{sessions: {key: cursor}}` adds sessions; at most 8 per connection (the oldest
  falls off). The cursor is the latest `after` the client holds for that session (from a page or
  a delta), unchanged. On subscribe the server compares it with the session's current state: if
  the generation is current and at most 200 rows are new or revised since it, it sends
  `transcript.append` with the new rows and `transcript.replace` with the revised older ones,
  each carrying the new cursor; otherwise `transcript.reset`, and the client fetches pages.
  `nil` means "nothing held": the server sends nothing until new rows arrive.
- New messages come as `transcript.append`, merged over 60 ms per session. A message that grew
  (a tool result arrived, another tool call folded into the same row) comes as `transcript.replace`
  with its `seq`. A rebuilt view is `transcript.reset`. Every delta carries the cursor that covers
  it, which the client stores as its new `after`.
- Transcript events are not in the ring: the paged fetch is the truth, and `seq` within the
  delta is the gap check (see Sync).

### Presence and lease

- `presence` is sent on connect, on every foreground or background change, on every change of the
  open session, and every 30 seconds as a lease. The server forgets a device's presence 45 seconds
  after its last `presence` or when its socket closes.
- While a device is foreground and `viewing` a session, and its `NotificationPrefs.suppressWhileWatching`
  is on (an absent registration counts as on), the Mac holds that session's push back from that
  device. A push about no one session (a limit, Autopilot, a Ready group) is held while the device is
  foreground at all. A device in the foreground on another session, or on the list, gets the push.
  A held request is sent to the device once it stops watching (it leaves the foreground, opens
  another session, closes its socket or its lease runs out) if nobody has answered it by then.
  Finished, health and limit pushes held this way are not sent late.
- The Mac sends every push for one collapse id in order, so a dismiss never overtakes its alert, and
  tries an alert again (2, 8 and 30 seconds later, or the relay's `Retry-After` up to 60) when the
  relay is unreachable, answers 5xx or 429, or reports a device `retry`. A 4xx, `gone` or `rejected`
  is final. A request answered meanwhile is not sent again.
- A request that ends with nobody answering it (`handedBack`, `turnFinished`, `sessionEnded`) does
  not get the relay's "Answered". The Mac replaces its notification, under the same collapse id,
  with a `health` push whose `body` says what happened. A Ready row that expired or was released
  leaves its notification as it is. The Mac keeps which phones show a request, question or plan in
  `remote/pending-pushes.json`; after a restart it replaces those notifications with a `health` push
  that says the request closed.

### Keepalive and backpressure

- The client sends WebSocket pings every 10 seconds (`sendPing`) and takes a socket whose pong
  doesn't come within 8 seconds for dead (close 4008, reconnect at once); the server closes a
  socket silent for 45 seconds. The server pings every 15 seconds too, with the same timeout.
  Nothing new is needed from the Mac: RFC 6455 pings are all the phone uses.
- A kept HTTP connection is used within 25 seconds of its last answer or not at all (the Mac closes it after 30; `sidead` 30 after the request, so one that took long to answer may be gone, and the next request opens another).
  While the app is in front, the phone keeps one: when none would last until the next WebSocket ping, a `GET /v1/ping`
  (`GET /v1/hello` without the capability) goes with this one. Whether it is answered changes nothing.
- Every frame and pong is proof the Mac is there. Back in the foreground, a socket with none for
  45 s (the server has closed it) is replaced at once; one with none for 25 s reads as not live
  until its ping answers. The ping gets 1.5 s after more than 10 s in the background, else 4 s.
  If the ping is still out after 0.5 s, a plain `GET /v1/hello` asks the Mac; if that answers
  and the socket stays silent for 2.5 s, the socket is replaced (iOS can kill a suspended app's
  socket without a close).
- Each connection has an outbound queue of at most 1 MiB. `usage.update` is coalesced to one per
  5 seconds, `session.upsert` per session to one per 250 ms (latest wins), transcript deltas per
  60 ms. `account.remove` goes out with the same coalesced `usage.update` pass; a phone from before it
  reads it as `.unknown`, moves its `seq` on, and drops the row at its next snapshot or
  `GET /v1/accounts`. If the queue still overflows, the server drops it and closes with 4008; the client
  reconnects with its `lastSeq`.

### Close codes

| Code | Meaning | Client does |
|---|---|---|
| 1000 | normal | nothing |
| 1001 | server going away (`bye` sent first) | reconnect with backoff |
| 4008 | too slow, queue dropped | reconnect at once with `lastSeq` |
| 4400 | no or bad `hello` | report a bug, reconnect |
| 4401 | unauthorized or revoked | stop, show "Pair again" |
| 4426 | protocol unsupported | stop, show which side to update |
| 4429 | too many connections (4 per device) | reconnect after 10 s |
| 4500 | internal error | reconnect with backoff |

Backoff: 0.5 s doubling to 30 s, with ±20 % jitter; reset after 30 s connected, on app foreground
and on network path change, which also end the wait. The first drop of a socket that reached
`welcome` (not after a `bye`) waits 125 to 250 ms instead; it still counts, so a Mac that keeps
dropping backs off. With no network at all the client waits for the path monitor (checking
anyway every 60 s) and reports cause `noNetwork`.

## WebSocket: /v1/ws/term/{name}

One socket per terminal view of a hosted session. This is the only definition of the terminal
wire format; [hosting](hosting.md#terminal-streaming) implements the Mac end and refers here. The
server attaches a new tmux client in a PTY it owns (`tmux -L sidea attach -f ignore-size -t
=<name>`); tmux repaints the whole screen on attach, so output is never replayed across
reconnects, only input is. Fixtures: `TermControl.*.json` for each case, and
`TermFrame.output.bin` / `TermFrame.input.bin` for the binary layouts.

### Frames

Text frames carry control JSON (`{"type", "data"}`, as everywhere); binary frames carry bytes.

| Direction | Binary layout |
|---|---|
| server → client, output | `0x01` then raw PTY bytes, coalesced about 4 ms, ≤ 32 KiB per frame |
| client → server, input | `0x02`, u32 big-endian `seq`, then bytes, ≤ 16 KiB per frame |

```swift
public enum TermControl: Codable, Sendable {
    // client → server
    case hello(viewer: String, cols: Int, rows: Int)         // "hello": viewer is a UUID per (device, terminal view), kept across reconnects
    case resize(cols: Int, rows: Int)                        // "resize"
    case live                                                // "live", no data: leave tmux's scroll mode; needs terminal.scroll
    // server → client
    case ready(epoch: String, applied: UInt32?, cols: Int, rows: Int, owner: String)
                                                             // "ready": applied = last input seq written for this viewer in
                                                             //  this epoch; nil when the server has no record of the viewer
    case ack(seq: UInt32, error: String?)                    // "ack": every input up to seq is in the PTY; error "too_large"
    case size(cols: Int, rows: Int, owner: String)           // "size": the size to render at; owner "mac" or "phone"
    case mode(copy: Bool)                                    // "mode": the session is in tmux copy mode (hosting, caveats)
    case exit(status: Int?, reason: String)                  // "exit": ended, killed; then close 4410
}
```

### Input, numbered and acked (from Codeman)

- Input seq starts at 1 per viewer and counts frames. The client persists unacked frames in the
  App Group outbox store, up to 256 KiB; past that it stops accepting keys and shows
  "Reconnecting".
- The server writes frames in order (one `write` per frame, so a key sequence never splits), acks
  at most every 50 ms (and after any frame that drains its queue), and remembers `applied` per
  viewer for 120 seconds after the socket closes, in memory.
- **Reconnect, same epoch, viewer known:** `hello{viewer}`, `ready{epoch, applied}`; the client
  drops frames ≤ `applied` and resends the rest at once. A frame with `seq ≤ applied` is dropped
  and acked again; one with `seq > applied + 1` closes the socket with 4422.
- **Uncertain delivery.** When `ready.epoch` differs from the epoch the frames were sent under
  (Side A restarted), or `ready.applied` is nil (the 120-second record expired), the client can't
  know which frames reached tmux, and a frame that carried Enter may already have run. It
  **discards every unacked frame**, never replays them, and shows a notice in the terminal view:
  "Side A restarted. Some keys may not have reached the session." Seq then starts again at 1.
  Freshness is never used to guess. Chat replies go through REST with persisted idempotency and
  aren't affected.
- A frame over 16 KiB is refused with `ack{seq, error: "too_large"}`. Pastes larger than 16 KiB
  are split by the client into consecutive frames, never inside a UTF-8 sequence. Predictive echo
  is client only and never changes what is sent.

### Size

`resize` asks; the server decides (Decision 5, hosting's Resize): the Mac's own client wins while
it typed in the last minute, otherwise the most recent phone size applies. Every change of the
effective size is a `size` message; the client lays out to it and letterboxes or scales if its
view is larger.

### Scrolling

Capability `terminal.scroll`. Wheel steps are ordinary input: SGR mouse reports (`ESC [ < 64 ; col ; row M`
up, 65 down; plus 8 for a one-line step in tmux's history). tmux hands them to a program that asked for
the mouse and otherwise shows its history, a mode every screen on the session shares. The server sends
`mode` once after `ready`, and within about a third of a second of a swipe starting and of it settling.
`live` leaves the mode. A phone that scrolled and went away without `live` is given 30 seconds before the
server leaves it. Without the capability the phone sends no wheel steps and no `live`; a server that
doesn't know `live` ignores it. `sidead` has no terminal socket yet, so it offers neither `terminal` nor
`terminal.scroll`.

### Backpressure and keepalive

When more than 1 MiB waits on the socket, the server stops reading the PTY; tmux drops what the
slow client can't take and redraws when it catches up. Keepalive as for events.

### Close codes

| Code | Meaning |
|---|---|
| 1000 | client closed |
| 1001 | server going away |
| 4401 | unauthorized or revoked |
| 4404 | no hosted session by that name |
| 4409 | more than 4 viewers on this session (the oldest is closed with it) |
| 4410 | session ended (`exit` sent first) |
| 4422 | input sequence gap |
| 4426 | protocol unsupported |

## WebSocket: /v1/ws/screen/{mode}

The Mac's screen as H.264 video, and with `mode` `control`, clicks, scrolls and keys back. Capability `screen` says the
Mac serves it; `screen.on` that its switch (Settings › iPhone › Screen, off by default) is on now. The upgrade needs a
`screen` signature by the confirm key whose subject is the mode (`view` or `control`), every time; a phone opens in
`view` and reopens in `control` only after its owner confirms. One viewer at a time: a new socket replaces the old,
which is told `refused{replaced}` and closed 4409. Types: SideAProtocol's `Screen.swift`. Version 1 (`ScreenHello.version`).

### Flow

1. Client: `hello{version, maxWidth, maxHeight, codecs: ["h264"]}`. Nothing else is accepted first (4426).
2. Server: `ready{version, route, displays, windows, control, limits}`. `route` is `relay` when the socket came through
   the tunnel, else `direct`; `limits` is the ceiling for that route. `control{allowed, reason}`: reasons `view`
   (opened to watch), `off` (Control switch off), `accessibility` (Side A not allowed in Accessibility), `locked`.
3. Client: `start{target?, fps?, session?}`. `target` is `{"display": id}` or `{"window": id}`; without one the Mac
   shows the frontmost window of the terminal app holding `session`'s Mac tab, else the main display. Sent again to switch.
4. Server: `started{target, width, height, fps, codec}`, then `quality{fps, bitrate, width, height, reduced}` whenever
   the rate changes, and binary frames.
5. Client, every second: `feedback{fps, dropped, rtt}` and `ping{t}`; the server answers `pong{t}` behind every frame
   already queued, so the round trip includes the wait. Six seconds without a message: `refused{timeout}`, 4408.
6. Client: `keyframe` after a decode failure or a gap; `bye` before it closes (backgrounding, leaving the view).

Input, client → server, only with `control.allowed`; anything else is dropped, at most 30 events a second (burst 60):
`pointer{kind: click | rightClick | doubleClick, x, y}`, `scroll{x, y, dx, dy}`, `key{key, modifiers}`, `text{text}`
(≤ 256 characters). Positions are 0 to 1 across the picture, top left first; scroll deltas are fractions of the
picture the content follows. `key` is a named key (`return`, `escape`, `tab`, `space`, `delete`, `forwardDelete`, the
arrows, `home`, `end`, `pageUp`, `pageDown`) or one lowercase character for shortcuts, with `command`, `option`,
`control`, `shift`; characters map to US-layout key positions. `text` is typed as Unicode, layout-independent.

### Frames (server → client, big-endian)

| Tag | Layout |
|---|---|
| `0x21` config | codec (1 = H.264), u16 width, u16 height, u8 count, each parameter set as u16 length + bytes. Before every keyframe |
| `0x22` video | flags (bit 0 keyframe), u32 seq, u64 µs since the stream started, AVCC NAL units (4-byte lengths). ≤ 900 KiB |

H.264 Constrained High, real time, no B-frames, VideoToolbox's low-latency rate control (H.264 only, so no HEVC in v1).
Keyframes come on request, on a new encoder, after any frame the Mac drops, and at least every 20 s.

### Pacing

The Mac encodes only when its socket has room (128 KiB queued over the relay, 256 KiB direct). The newest capture
replaces one not yet encoded, so a slow link drops whole captures before encoding and never queues stale frames;
an encoded frame is never dropped except one that wouldn't fit under the 1 MiB socket limit, which forces a keyframe.
Every second the bitrate goes down a quarter when captures were skipped, the queue sat at the gate, the phone dropped
frames or the round trip passed 700 ms (relay) or 300 ms (direct); it goes up 15 % after two clean seconds of sending.
Frame rate follows bitrate: the route's ceiling at ≥ 50 % of its bitrate, two thirds at ≥ 20 %, a third (at least 5) below.

| Route | fps | long edge | bitrate | floor | start |
|---|---|---|---|---|---|
| direct (LAN, tailnet) | 30 | 1600 px | 8 Mbit/s | 0.4 Mbit/s | 3.2 Mbit/s |
| relay | 15 | 1280 px | 1.5 Mbit/s | 0.15 Mbit/s | 0.9 Mbit/s |

### Screen budget

The relay's limits allow video: one Mac socket carries 16 MiB/s (64 MiB burst) and 4,000 frames/s, and a stream's
256 KiB credit window gives at most 256 KiB per round trip, about 2.6 MB/s (21 Mbit/s) at 100 ms and 0.85 MB/s
(7 Mbit/s) at 300 ms. The ceiling of 1.5 Mbit/s (about 190 KB/s) is set by what else that socket and the install's
day carry, not by bandwidth: 64 GiB per install per UTC day in both directions closes every socket until midnight when
spent, and an hour at 1.5 Mbit/s is about 0.7 GB (an hour at 8 Mbit/s would be 3.6 GB). It is about 6 to 24 tunnel
frames a second, roughly 4,000 billed Durable Object requests an hour at most. Bytes waiting in the tunnel and the
loopback splice are invisible to the Mac's socket queue, hence the phone's round trip in `feedback`. So the relay gets
the same video at 15 fps and 1280 px, adapting down to 0.15 Mbit/s and 5 fps, and the phone says "Reduced quality over
relay"; there is no separate still-image mode, since H.264 at 5 fps carries a still screen in less than a JPEG a second.

### Close codes

| Code | Meaning |
|---|---|
| 1000 | client closed, or `bye` |
| 1001 | server going away (sleep, quit, Remote off) |
| 4401 | unauthorized or revoked |
| 4403 | the Screen switch is off (`refused{off}` first) |
| 4408 | no feedback for 6 s (`refused{timeout}`) |
| 4409 | another device started watching (`refused{replaced}`) |
| 4410 | ended on the Mac (`refused{ended}`) |
| 4412 | Side A isn't allowed in Screen Recording (`refused{permission}`) |
| 4426 | no `hello`, an unknown mode or version, or a binary frame from the client |
| 4500 | capture failed (`refused{failed}`) |

The client reconnects with backoff (0.5 s doubling to 10 s, with a fresh signature each; one Face ID holds 5 minutes)
on 1001, 1006 and any code not listed here, and stops with a state of its own on the rest, 4408 included, whether
or not the `refused` before it arrived. The table is `ScreenClose` in the protocol package, with each refusal's
code and words on `ScreenRefusal`, which the Mac and the phone both read.

## Moves: a session goes to another computer

Design and reasons: [moving-sessions-prd.md](../moving-sessions-prd.md). The sender is another computer running
Side A, paired like a phone and carrying the `computer` capability; the receiver advertises `moves`. Every route
needs the sender's token. The receiver starts the conversation only on `commit`, at most once, and never after
`abort`; the sender starts it again only when the receiver says it did not.

| Route | Body | Answer |
| --- | --- | --- |
| `POST /v1/moves` | `MoveOffer` | 200 `MoveAnswer`; 409 `move_refused` with the sentence to show |
| `POST /v1/moves/{id}/parts/{name}/{index}` | raw bytes, at most 512 KiB, in order from 0 | 204; 409 `move_refused` when `index` is not the next one |
| `POST /v1/moves/{id}/stage` | `MoveStage` | 200 `MoveState` (`staged`); 409 `move_refused` and nothing kept |
| `POST /v1/moves/{id}/commit` | `MoveCommit`, or none | 200 `MoveState` (`live`); 409 `move_refused` |
| `POST /v1/moves/{id}/abort` | none | 200 `MoveState` (`discarded`, `none`, or `live` when it already started) |
| `GET /v1/moves/{id}` | | 200 `MoveState` |

Part names are `manifest.json`, `conversation.json`, `workspace.bundle`, `conversation.tar` and `extras.tar`. The
two JSON parts are the sending bridge's own description of the others (`bridge/move.py`), checked by the receiving
bridge; they are not wire types. A repeated part with the index just written is accepted and ignored, so a
retried request is safe.

Only a linked computer may call these: a token that belongs to a phone gets 403 `not_computer`.

`MoveState.status` is `live` only once the session has started. Between the commit request and that, it is
`starting`: the sender waits and asks again, and neither restarts the session nor deletes its login on it. A second
commit request in that time gets 503 `in_progress`. A session that started and later left the receiver for a third
computer still answers `live`. Move ids are `mv-` and lowercase hex, and anything else is refused; an offer whose
`from.id` is not the computer the token is linked as is refused.

**The account.** `MoveOffer.account` names the account the session runs on by the email its login belongs to. The
answer's `account` is `here` (signed in to it: nothing is sent), `wanted` (not signed in to it; another account
here can run the session) or `missing` (nothing here can run it). For `wanted` and `missing` the sender may put the
login in `MoveCommit.login`. It has taken the login out of use first, and deletes its copy only when the answer's
`MoveState.account` is that email; on a refusal it puts the login back, and while the outcome is unknown it keeps
the copy unused. A receiver that stored a login and then could not start the session deletes it again before it
answers. A computer's own login (the one its terminals use) is never sent.

### Linking two computers

Computer A pairs with computer B as a phone does (`POST /v1/pair`), with the `computer` capability in its
`DeviceInfo` and software signing keys as `confirmKey` and `unlockKey`. That lets A reach B. A then makes B a
device of its own and sends it the other half:

| Route | Body | Answer |
| --- | --- | --- |
| `POST /v1/computers` | `ComputerLink` | 200 `ComputerLinked`; 403 `not_computer` unless the caller paired as a computer and `mac.id` is not this host |
| `DELETE /v1/computers/{id}` | | 204: the caller (host id `{id}`) unlinked; this host forgets its link to it and the caller's own device |
| `GET /v1/computers` | | 200 `ComputerList`: the computers this host can send a session to |

### Moving a session from the phone

A session with the `move` ability can be sent to a computer in `GET /v1/computers`. The phone is paired with each
computer separately, so after a move it opens the session on the destination, whose host id is the computer's id.

| Route | Body | Answer |
| --- | --- | --- |
| `POST /v1/sessions/{id}/move/preview` | `MoveRequest` | 200 `MovePreview`; 409 `move_refused` with the reason. Nothing is stopped |
| `POST /v1/sessions/{id}/move` | `MoveRequest`, signed `action` `moveSession` (target the session id, the body), Face ID key only | 202 `MoveRecord` (`moving`, or `waiting` for `afterTurn`); the move runs on |
| `GET /v1/moves` | | 200 `MoveList`: sessions this host is sending, has sent and not got back, or lost track of, newest first, moves waiting for a turn to end, and moves that failed in the last ten minutes |
| `POST /v1/moves/{id}/check` | | 200 `MoveRecord` after asking the other computer again |
| `DELETE /v1/moves/{id}` | none (`moves.when`) | 204: the waiting move is cancelled and the session stays; 409 `move_refused` once it has started; 404 `no_move` when there is none |

`GET /v1/moves/{id}` stays the receiver's `MoveState`, for the sending computer.

In `POST /v1/sessions/{id}/move` and its preview, `{id}` may also be the conversation of a session that arrived on this
host by a move and whose agent has exited since (quit, or crashed). It is still this host's, so it moves from the folder it landed in, with nothing to stop, and the
login that came with it goes on by the same rules; a move of it that is undone starts nothing. This is how Bring Back
reaches it. When that folder is gone, 409 `move_refused` says so.

**When it goes** (capability `moves.when`). `MoveRequest.when` is an open enum, absent meaning `idle`: the session moves
only if it is idle now, and a working one is refused, which is all a host without the capability does. On a host
with it, a working hosted session has the `move` ability too, and `when` says how it goes:

- `afterTurn`: both computers are asked at once (preview and move alike), and a refusal comes back with nothing
  stopped. The host then remembers the request, across a restart, and answers `MoveRecord` `waiting`. When the
  session's turn ends it moves by itself under the same id, every check asked again; a refusal then leaves it running
  and the record `failed` with the reason. One request per session; it is dropped, as `failed`, when the session
  ends, the computer is unlinked, or two hours pass. `DELETE /v1/moves/{id}` cancels it until it starts.
- `now`: after the same checks, the host interrupts the turn as a hosted Stop does, cutting off the tool call in
  progress, and moves the session once it is idle; the record is `moving` from the start. If the session does not go
  idle within 30 seconds, nothing moves and the record is `failed`.

A session that is waiting for an answer can go `afterTurn` but not `now`. The signature covers `when`, so a host that
does not know the field computes another subject and refuses the move rather than moving it as `idle`.

### Standby: checkpoints kept on another computer

A computer with a standby sends it a checkpoint of each hosted session when the session's turn ends, at most once
a minute and only when something changed. A checkpoint is one consistent point: the workspace and the conversation
as they were with the agent idle. The standby (capability `standby`) keeps the newest per conversation and runs
nothing. If the first computer disappears, the phone can continue a checkpoint on the standby **as a copy**: a fork
with a new conversation id, since the first computer cannot be told and may still be running the original.

| Route | Body | Answer |
| --- | --- | --- |
| `POST /v1/standby` | `StandbyOffer` | 200 `MoveAnswer` (`have`); 409 `move_refused`. Linked computers only |
| `POST /v1/standby/{id}/parts/{name}/{index}` | raw bytes, as a move's parts | 204 |
| `POST /v1/standby/{id}/keep` | `MoveStage` | 204 once checked and kept; the older checkpoint of that conversation is deleted |
| `DELETE /v1/standby/{conversationID}` | | 204: the sender's checkpoints of that conversation are deleted (`all` for every one it sent) |
| `GET /v1/standby` | | 200 `StandbyList` |
| `POST /v1/standby/{conversationID}/copy` | none, signed `action` `copyStandby` (target the conversation id), Face ID key only | 201 `MoveState` (`live`, the hosted session and its folder) |

## Calls

Capability `call` (Mac): Calls is on in the Mac's settings (off by default) and the Mac holds an OpenAI key (the one
dictation uses). The design and its reasons are in [call](call.md). The phone's audio goes to OpenAI's Live API over
WebRTC; the Mac creates the Live session with its key, holds the session's control socket for the whole call, decides
what each delegation asks for (Claude on the Mac's own login, or OpenAI's delegated model) and turns an instruction into
a proposal. The Mac never types into or replies to a session for a call: an instruction reaches the agent only as the
phone's own signed `POST /v1/sessions/{id}/reply`, which the phone sends as soon as the proposal arrives.
Types are in `SideAProtocol/Call.swift`.

| Route | Body | Answer |
| --- | --- | --- |
| `POST /v1/sessions/{id}/call` | `CallStart` `{sdp, voice?, handsFree?}`: the phone's WebRTC offer (at most 64 KiB), a built-in voice (omitted: the one picked in the Mac's Settings) and the hands-free grant (below); signed `call` by the unlock key, or the confirm key for the grant; `Idempotency-Key` | 201 `CallStarted` `{callID, sdp, leaseSeconds, maxSeconds?, handsFree?}`; 409 `call_busy` (one call per Mac), 429 `call_limited` (`Retry-After`), 502 `call_key_refused` / `call_failed`, 503 `call_off`, 504 `call_unreachable` |
| `GET /v1/sessions/{id}/call` | | 200 `CallUpdate`: the call on that session, or the last one ended there in the past 10 minutes; 404 `call_not_found` |
| `POST /v1/sessions/{id}/call/{callID}/lease` | none | 200 `CallLease` `{leaseSeconds, state}` |
| `DELETE /v1/sessions/{id}/call/{callID}` | | 204; the call ends (`hungUp`) |
| `POST /v1/sessions/{id}/call/{callID}/proposals/{proposalID}` | `CallProposalAck` `{outcome: sent\|discarded\|failed\|withdrawn, item?: {key, delivery?}, reason?}` | 200 `CallUpdate`; 409 `call_proposal_gone` (not the proposal waiting, an answer it doesn't take, or an outcome this Mac doesn't know; look again) |
| `DELETE /v1/sessions/{id}/call/{callID}/hands-free` | | 200 `CallUpdate` without `handsFree`; the call's hands-free grant ends (capability `call.handsFree`). Again, or with none, the same |
| `POST /v1/sessions/{id}/call/failed` | `CallStartFailure` `{stage, code?}`: where a call this phone couldn't start stopped (`microphone`, `page`, `offer`, `sign`, `host`, `connect`) and a short code (`NotReadableError`, `call_off`, `URLError -1001`), never words; `Idempotency-Key` | 204; one line in the Mac's Remote log (capability `call.report`). Only the pairing: it changes nothing |

Every route but the start and the report answers 403 `call_not_owner` to a device other than the one that started the
call.

- **Start.** The signature's subject is `<sessionID>:<base64url SHA-256 of the offer's UTF-8>`
  (`ConfirmMessage.subject(callSession:offer:)`), so a signature for one offer starts nothing else. The Mac attaches to
  the Live session's control socket before it answers; a Mac that can't attach hangs the session up and answers
  `call_failed`, so the phone never connects audio with no broker behind it.
- **Hands-free grant** (capability `call.handsFree`). In a session that runs without asking (`PermissionMode
  .withoutAsking`: `bypassPermissions`, `auto`, `dontAsk`, `dangerFullAccess`, `never`) the phone may ask for it with
  `CallStart.handsFree: true`, signed by the confirm key over `ConfirmMessage.subject(callSession:offer:handsFree:)`,
  which ends in `:handsFree`; the unlock key, or the plain subject, gets 401. The Mac takes it only where it too reads
  the session as running without asking, and answers `CallStarted.handsFree: true`; elsewhere the call starts without
  one. `CallUpdate.handsFree: true` while it holds; absent once it ends (the call ends, the route above, or the Mac,
  reading the session's mode for a tick, a proposal, a reply naming the call or a follow-up it queued, can't find the
  session, can't read the mode, or reads one that doesn't run without asking), and it is never given back during that
  call, whatever the mode does next. A phone that hears it ended before the start's answer ignores the answer's
  `handsFree`. Under it, a proposal the base rule would take Face ID for and the granted rule
  (`ConfirmPolicy.reply(_:sessionMode:granted:)`) wouldn't carries `handsFree: true` when the caller's last turn
  qualifies: it was handed over (`session.delegation.created`) with words of the caller's own that reached the Mac within
  15 seconds before, on its monotonic clock, that the voice hadn't already answered and that weren't its own echo, the
  newest of them reached the Mac within 15 seconds of the proposal, and no hands-free proposal went on the turn yet
  (call.md, "The turn rule"). The granted rule never lifts a `!` or `/` command, read by the text's first code point past
  whitespace, newlines, and control and format characters (`ConfirmPolicy.lead`), nor text that has a control or format
  character other than `\n` and `\t` (`ConfirmPolicy.grantable`). The phone sends it signed by the unlock key with
  `RemoteReply.call` naming it. The reply route takes the unlock key for it only while the proposal waiting on that
  device's live call has that id and is hands-free, the session still runs without asking, the reply's `text` equals
  the proposal's scalar for scalar, its `seen` equals the proposal's, its delivery is one `CallDelivery.admits` for the
  session as the Mac's planner reads it in the step that plans the reply (an `afterTurn` proposal goes as `followUp`; as
  `submit: queue` only to a Codex session; as a plain reply only to a session no turn is running in; never as a `note`;
  `now` any way but keys; `restart` never), it has no keys, attachments, `replaces` or `promotes`, and it has an
  `Idempotency-Key`. The first key that names a proposal takes it; another key naming it needs the confirm key; a retry
  under the same key is answered from the first. A grant that ends between the signature check and the send, or a turn
  that starts before the plan, answers 409 `gate_changed`. Anything else needs the confirm key as
  before. A follow-up it queues is recorded with the unlock key's standing and counts as the confirm key's at the turn's
  end only while that call is live, its grant on and the session's mode still one that runs without asking; otherwise
  it is dropped `outranked`. Absent fields mean no grant, so an old phone or Mac goes on as before.
- **Lease.** `leaseSeconds` is 30. A call whose lease isn't renewed in time ends (`leaseLapsed`). A call also ends at
  `maxSeconds` (20 minutes, less when the hour's minutes are nearly used: `tooLong`), and when the device is unpaired
  (`revoked`), the key is removed (`keyRemoved`), Calls is turned off (`callsOff`), Remote is turned off (`remoteOff`),
  the Mac is about to sleep (`sleep`), the session has ended (`sessionEnded`), OpenAI closed it (`provider`), or the
  control socket was gone longer than OpenAI's 3-second replay (`lostMac`). Each closes the Live session.
- **`call.update`.** `{at, type: "call.update", data: CallUpdate}` on the events socket, to the calling device's
  sockets only. It has no `seq`, is not in the replay ring and isn't a state event: a phone that reconnects reads the
  call back with `GET`. A phone without the capability decodes it as an unknown event.
  `CallUpdate` is `{callID, sessionID, state, proposal?, ended?, handsFree?}`; `state` is `live`, `ending` or `ended`,
  `ended` a `CallEndReason`. All are open strings.
- **Proposals.** `CallProposal` `{id, text, delivery: now|afterTurn, turnID?, seen?, state, reason?, handsFree?}`. One at a time.
  Hands-free: the phone sends a `proposed` one at once, with no tap, as its ordinary signed reply with exactly `text`,
  as `delivery` says, carrying `seen` and `turnID`, so it is refused as `session_moved_on` like any reply when the turn
  moved on. The exception is words the reply route needs Face ID for in that session (`ConfirmPolicy.reply`: a `!`
  command, a permissive session, or one whose mode the phone doesn't know): the phone shows those with Send and
  Discard and sends only once the user confirms, unless the call's hands-free grant covers it (above). A hands-free send never asks for Face ID by itself; one the Mac
  refuses with `confirm_required` is acknowledged `{outcome: failed, reason: "confirm_required"}`, and the proposal
  stays `proposed`, waiting for Send.
  After sending, the phone acknowledges `sent` with the reply's `key` and `delivery` from its `ReplyResult`. The state
  then follows the reply's receipt: `sent`, `queued`, `read` or `failed`, forward only. `discarded` (Discard, or
  `withdrawn` before it went) sent nothing. Later answers the Mac takes: `sent` after the phone's own `failed` for the
  same proposal (its Retry got the reply through), and `withdrawn` after `sent` or `queued` (Take Back removed it
  before the agent read it; the state becomes `withdrawn`). A proposal whose turn moved on before it went is `stale`:
  not sent, and nothing takes its place (the voice asks); the phone never sends a `stale`, `failed`, `withdrawn` or
  `discarded` one. `withdrawn` is also the voice taking it back before it went. A proposal not sent in 2 minutes is
  `failed`. When the reply went through but its acknowledgement didn't arrive, the Mac finds the reply in its own
  record of replies and calls the proposal `sent`; nothing is ever sent twice. The same acknowledgement again gets the
  same answer; a different one gets `call_proposal_gone`.

### Setting calls up from the phone

Capability `call.setup` (Mac): the phone can read and change Calls, pick the voice and send the OpenAI key, so a Mac
that isn't set up for calls is set up from the phone. The phone shows the session's Call button on a Mac with `call` or
`call.setup`; with `call.setup` alone, the button opens setup instead of a call. A Mac without either has no button.
`call` comes and goes with Calls and the key, and only `hello` says so: after turning Calls on or off the phone reads
`hello` again (`SyncEngine.refreshHello()`). Types are in `SideAProtocol/CallSetup.swift`.

| Route | Body | Answer |
| --- | --- | --- |
| `GET /v1/call/settings` | | 200 `CallSettings` `{on, hasKey, voice, voices, pricePerMinute?}` |
| `POST /v1/call/settings` | `CallSettingsChange` `{on?, voice?}`, signed `callSetup` by the unlock key, by the confirm key with `on: true`; `Idempotency-Key` | 200 `CallSettings`; 400 `bad_request` (a voice the Mac doesn't know), 403 `forbidden` (`on: true` from a linked computer, whose confirm key is software, not Face ID), 409 `call_no_key` (`on: true` with no key) |
| `POST /v1/call/key` | `CallKey` `{key}`, at most 512 bytes, signed `callSetup` by the confirm key; `Idempotency-Key` | 200 `CallSettings` (`hasKey: true`); 400 `bad_request` (spaces, control or format characters in it, or empty), 401 `unauthorized` (the phone was unpaired while the Mac checked), 403 `forbidden` (a linked computer), 422 `call_key_invalid`, 502 `call_failed`, 504 `call_unreachable` (OpenAI out of reach, or the check ran too long: the key wasn't saved) |
| `DELETE /v1/call/key` | signed `callSetup` by the confirm key over `key:remove`; `Idempotency-Key` | 200 `CallSettings` (`hasKey: false`: Dictation and calls have no key until one is added); 403 `forbidden` (a linked computer) |
| `GET /v1/call/voices/{voice}/sample` | `?retry=1` to make again a live sample that failed within the hour; signed `callSetup` by the unlock key to make a live one (below) | 200 `audio/mpeg` (the speech endpoint's voices) or `audio/mp4` (AAC, the rest), `Cache-Control: private, max-age=86400`; 401 `confirm_invalid` (signed, but not over this voice and ask), 404 `call_no_sample` / `call_not_made` (a live one not made yet, asked unsigned), 409 `call_no_key`, 429 `call_limited` (the hour's or day's live samples are made, or this voice's failed within the hour), 502 `call_key_refused` / `call_failed`, 503 `call_busy` (a call is on, `Retry-After`), 504 `call_unreachable` |

- **Settings.** `CallSettings.hasKey` says whether the Mac holds a key, never which. `voices` is every built-in voice in
  the order the phone shows them; `CallVoice` `{name, accent?, sample?}` has `accent` where OpenAI names one and
  `sample: true` where the Mac can make one (every voice, from 0.5.67). `voice` is the one calls use; a change takes effect on the next call.
- **Key.** The phone sends the key once, over the paired connection's pinned TLS, signed by the confirm key after a Face
  ID that says which Mac it goes to. The Mac refuses a key that isn't exactly what was signed (no trimming), checks it
  with OpenAI first (the same check as Dictation's Test: transcribing a short sample), and saves it only if OpenAI took
  it, in the same keychain item Dictation uses, so Dictation and calls share it. The check has its own 25 s timeout and
  the Mac saves nothing once `CallSetupRoute.keyWaits` less 5 s has passed, so a phone that gave up waiting (45 s) never
  finds a key saved behind it; it reads the settings again instead. Nor does it save for a phone unpaired while it
  checked, or for a linked computer, which can neither set nor remove the key. It is never in an answer, a log line or
  the idempotency record, which keeps only the body's SHA-256 and the answer. remote.log notes that a key from that
  device was saved or not, and why, and when one was removed.
- **Samples.** The Mac makes a voice's sample with the key the first time one is asked for: OpenAI's speech endpoint
  (`POST /v1/audio/speech`, `gpt-4o-mini-tts`, mp3, one sentence naming the voice) for the voices that endpoint has,
  and for the rest a few seconds of a live session in that voice reading the same sentence, encoded as AAC in MP4
  (docs/remote/call.md). A speech sample is made on the token alone (ten voices, a fraction of a cent each, kept once
  made). A live one spends seconds of Live minutes, so the Mac makes it only for a request signed by the unlock key over
  `sample:<voice>`; unsigned, one already made is served and one that isn't is 404 `call_not_made`. Live samples are
  made one at a time, at most 12 an hour and 36 a day, counted in `remote/call-samples/live-samples.json` so a relaunch
  doesn't reset them; a voice whose live sample failed isn't tried again for an hour except by a request signed over
  `sample:<voice>:retry` with `?retry=1` (the phone's Retry). Past either, 429 `call_limited`. Nothing is made while a
  call is on (503 `call_busy`, `Retry-After`); one already made is still served. `CallSampleAudio` tells the two apart
  by the MP4's `ftyp`.
  It keeps it on disk under its voice, model and sentence, and in memory, so one the disk won't keep is still made once;
  a second ask while the first is being made waits for it. A voice name is `[a-z0-9_-]`, at most 64 characters; any
  other is 404. A voice OpenAI won't speak there (its 400 names the voice) answers 404 and isn't asked for again until
  Side A restarts; any other 400 or 404 from OpenAI is its error (502 `call_failed`) and can be asked again. The phone
  fetches the page's sample as it lands, signed, and its neighbours' ahead, unsigned, so the look-ahead brings only
  samples already made; none while a call is on. It keeps them in its caches.

## Push payloads

What the Mac puts inside a push and what the phone reads out of it. The relay's own API (signed
requests, `/v1/send`, limits) is in [relay-and-release](relay-and-release.md); the shapes the Mac
and the phone share through it are here. Fixtures: `PushPayload.*.json`, `ActivityContentState.*.json`
and `Envelope.*.bin` with a known key (v2 is current; the v1 vector stays to check that it's refused).

### APNs payload as delivered

```json
{ "aps": { "alert": { "loc-key": "PUSH_REQUEST_FALLBACK" }, "mutable-content": 1,
           "category": "REQUEST", "sound": "default", "interruption-level": "time-sensitive" },
  "e": "<base64url envelope for this device>" }
```

- The envelope key is `e`. The Mac's send carries `sealed` as a map, one envelope per destination
  device, `{"<deviceId>": "<envelope>", …}`, because the key and the AAD are per device; the relay
  puts each device's envelope under `e` in that device's push.
- **Envelope:** `base64url(0x02 ‖ keyId(4) ‖ nonce(12) ‖ ciphertext ‖ tag(16))`, ChaCha20-Poly1305
  with the per-device push key, `AAD = 0x02 ‖ keyId ‖ len‖category ‖ len‖collapseId ‖ len‖deviceId`
  (2-byte big-endian lengths; v1 retired, see relay-and-release).
- **Wire categories** (the relay's allowlist; each has a fixed `loc-key` shown if the Service
  Extension can't run):

| Category | `loc-key` | Payload `t` |
|---|---|---|
| `REQUEST` | `PUSH_REQUEST_FALLBACK` | `request` (gate `.lockScreen` or `.unlock`) |
| `REQUEST_DESTRUCTIVE` | `PUSH_REQUEST_FALLBACK` | `request` (gate `.biometric`) |
| `QUESTION` | `PUSH_QUESTION_FALLBACK` | `question` |
| `PLAN` | `PUSH_PLAN_FALLBACK` | `plan` |
| `FINISHED` | `PUSH_FINISHED_FALLBACK` | `finished` |
| `LIMIT` | `PUSH_LIMIT_FALLBACK` | `limit` |
| `HEALTH` | `PUSH_HEALTH_FALLBACK` | `health` (a flag started: `sid`, `title`, `body` = the flag's words) |
| `ROTATION` | `PUSH_ROTATION_FALLBACK` | `rotation` (`title` "Now on Personal", "All out", "Fable out" or "Work is full"; `body` a reason, or `account` and `resetsAt` for who is back. Account names and a limit's numbers only) |
| `TEST` | `PUSH_TEST_FALLBACK` | `test` (Test Connection; no actions) |
| `ANSWERED` (relay `kind: "dismiss"` only) | `PUSH_ANSWERED` | none: no envelope, replaces the collapse id |
| `MAC_QUIET` (the relay's own; the Mac can't send it) | `PUSH_MAC_QUIET` ("Your Mac has gone quiet") — passive, silent, priority 5, opt-in (`macQuiet` defaults off; clean `sleep` never alerts) | none: no envelope, no `mutable-content`, so the Service Extension never runs. `q` = the Mac's `macID` (the Live Activity's), which the phone matches to a paired Mac and opens. Collapse id and `thread-id` `mac-quiet-<macID>`, one per Mac. The all-clear is not an alert: a background push (`content-available`, `apns-push-type: background`, priority 5, no collapse id) with `back` = the Mac's `macID`, which the app answers by removing the delivered `mac-quiet-<macID>` notice and showing nothing. An older phone ignores it, so its notice stays until it is swiped away |

- The phone registers local categories with the same names, plus two that never travel.
  `REQUEST_SAFE`: the Service Extension switches a `REQUEST` to it only when the decrypted,
  authenticated payload says `gate: "lockScreen"` (ios-app 5.1). `OPEN` (Open only, no Allow): any
  `REQUEST` or `REQUEST_DESTRUCTIVE` whose payload was cut to fit (`full: false`) becomes `OPEN`,
  whatever its gate, so nothing is allowed unseen. Decryption makes only those two changes, and
  `PushCategory.local(for:)` is the one place both are decided.

**Token verification push.** A new or changed APNs token starts unverified at the relay, which
sends it one silent push, `{"aps": {"content-available": 1}, "verify": {"install": "<installID>",
"device": "<deviceID>", "challenge": "<16 bytes base64url>"}}`. The app answers
`POST /v1/device/verify {challenge}` to the relay with its `d1.…` bearer. Until then a send to
that device returns `unverified` (relay-and-release, Endpoints).

### Sealed payload (plaintext before sealing, at most 2,048 bytes)

```swift
public struct PushPayload: Codable, Sendable {   // tagged by "t"
    public let v: Int                    // 1
    public let t: String                 // request, question, plan, finished, limit, health, test
    public let mac: String               // MacInfo.id
    public let sent: Timestamp
    // request
    public let rid: RequestID?, sid: SessionKey?
    public let title: String?            // "Allow Bash" (RemoteRequest.headline)
    public let subtitle: String?         // "side-a · Work"
    public let body: String?             // the command or detail, cut to fit
    public let gate: AllowGate?
    public let risk: IslandRisk?, riskReason: String?
    public let agent: AgentProvider?
    // question: every question with its options, or full == false
    public let questions: [IslandQuestion]?
    // plan: the plan's markdown, or full == false
    public let plan: String?
    public let full: Bool?               // false: content didn't fit; the extension offers Open only
    // finished
    public let turnID: String?, summary: String?
    // limit
    public let account: String?, window: String?, percent: Int?, resetsAt: Timestamp?
}
```

- **Budget.** The Mac fills a payload to at most 2,048 bytes before sealing (the relay caps the
  envelope at 3,000 characters and the APNs payload at 4 KB). A request's `body` is cut to fit. A
  question set or plan that doesn't fit whole is sent with `full: false` and without
  `questions`/`plan`: the notification says "Claude has a question · Open to answer", and the
  Content Extension shows Open instead of partial options, so nobody answers a question they
  couldn't see in full.
- `finished` carries `turnID`, which the Reply action sends back as `RemoteReply.turnID`, and
  `faceID: true` when a reply to the session takes Face ID now (`ConfirmPolicy.session` of its mode,
  as the reply route judges it). The phone then offers a Reply that opens the app instead of one the
  Mac would refuse; a Mac that never says gets the background Reply, whose refusal puts the words
  in the app's field.
- When a turn leaves Ready, the Mac re-sends Ready with the turns left (`quiet`, level `passive`)
  to the phones it showed on, or sends the relay's dismiss for Ready's collapse id once none are
  left; a turn pushed on its own is dismissed under its own collapse id.

### Live Activity content state

ActivityKit pushes skip the Service Extension, so `content-state` and the attributes reach Apple
and the relay in plaintext. They hold **counts, times and opaque ids only**:

```swift
struct MacActivityAttributes: ActivityAttributes {
    let macID: String                    // base64url(SHA-256("SideA macID v1\n" + installID)[0..<12]); never the Mac's name
    struct ContentState: Codable, Hashable {
        var working: Int
        var waiting: Int
        var topRequest: String?          // a random request id, or nil
        var soonestReset: Date?          // encoded as seconds since 2001 (ActivityKit's default Date decoding)
        var tightestPercent: Int?        // 0–100
        // capability activity.focus (phone) and relay feature activity.focus; all three absent otherwise
        var focus: String?               // ActivityFocusTag of the session that matters most, 16 characters
        var focusPhase: String?          // "working" or "done" (ActivityPhase, open)
        var focusSince: Date?            // seconds since 2001: when that turn started working, or finished
    }
}
```

All words (session title, project, account, command) come from the phone's decrypted local cache
(the Service Extension writes each decrypted request, keyed by id, to `shared.sqlite`); when
`topRequest` isn't there, the activity says "1 needs you" and its buttons open the app. A
push-to-start carries `attributes: {macID}` and the generic alert iOS requires
(`ACTIVITY_START_TITLE`, `ACTIVITY_START_BODY` loc-keys).

**Focus.** `focus` names one session without saying which:
`K = HKDF-SHA256(pushKey, salt: none, info: "SideA activity focus v1", 32 bytes)` and
`ActivityFocusTag = base64url(HMAC-SHA256(K, sessionID)[0..<12])`, from that phone's own push key
but not the key that seals its notifications, so Apple and the relay can't tell a session id (a
UUID, or `tmux-<name>`, which can hold words) from it, nor match it across phones or to a collapse
id. It is stable: every update about a session carries the same tag while the phone stays paired,
so the relay and Apple can link those updates to each other (SECURITY.md). The Mac keeps the
session id beside the counts, never in the wire type, and makes each phone's tag only as it builds
that phone's send; `focusSince` goes in whole seconds. The fixtures
`ActivityContentState.working-focus` and `.done-focus` pin the tag for the key of 32 bytes of 7
(`xx5UIAHvYXlbvDTf` for session `8c1d2f3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f`). The phone looks the tag up
in its App Group store, which only the phone writes (ios-app 5.4): the title, the step and a
finished turn's summary never travel in a Live Activity push. The relay's check that `focus` is 16
base64url characters is a shape check: it refuses a UUID, but a 16-character `tmux-` id would pass,
so the tag is what keeps an id off the wire, not the relay.

The Mac picks the focus: the newest finished turn still in Ready (not snoozed, its session still
listed) while it finished under 2 minutes ago or nothing else works, `done`, `focusSince` = when it
finished; else the session that has worked longest, `working`, `focusSince` = when it went working,
held for as long as it stays working so a row's status time moving never changes the state; else
none. Neither changes as steps go by, so the focus adds no updates of its own beyond the one that
hands a finished turn's focus back to a working session after the 2 minutes, and that one rides the
next update the counts cause: Done stays on the compact island while nothing else works, and with
other sessions working it gives way to the longest-working one's timer.

**Done alert.** A finished turn signals a phone once. A phone sent the turn's `FINISHED`
notification gets the update that shows it `done` quietly, queued behind that notification, so the
Service Extension has written the turn's words before the card changes; the notification brings
the sound. A phone that draws the focus but has Finished notifications off gets that update as
`alert: "done"` instead (relay-and-release, Send), which lights the phone with no sound. A phone
that wasn't notified for another reason (a snoozed session, a short turn, someone at the Mac) gets
it quietly. The Mac numbers each phone's sends, and a done update that waited behind a notification
is dropped if a newer one has gone meanwhile, so it never puts an older card back.

**Compatibility.** A phone without `activity.focus` in its `hello`, and every phone behind a relay
whose responses don't say `sidea-features: activity.focus`, is sent the five older fields only and
no alert; its card is compared on those alone, so a focus change sends it nothing. A phone before
the focus decodes the newer state and ignores the three fields. The Mac takes the header only from
the relay's own answers. Until it has one, a phone that draws the focus waits for the relay's answer
to one request (asked at most once a minute) before its card moves, so its first card can already
carry the focus; a phone that doesn't draw it, and a card with a request waiting, goes at once, and
the focus follows with the answer. Turning Remote off drops whatever waited. A relay that answers
400 about the focus or the alert is sent that state again without them, and no focus until its
`sidea-features` header changes from what it said then (a relay rolled back and deployed again is
tried again); a 400 about anything else is that send's alone. `focusPhase` is open on the phone, but the relay takes only the
phases it knows: a new phase needs a new feature word, or a relay that doesn't know it refuses the
send and the Mac stops sending that relay the focus.

## Versioning and compatibility

The Mac app (Sparkle) and the phone app (App Store) update on their own schedules, and the phone
may talk to several Macs of different versions. The rules:

1. **One major per path.** `/v1` changes only additively: new endpoints, new optional fields, new
   open-enum values, new event types, new action kinds (with `tool` and `arguments`). Renaming or
   removing a field, changing a type, or making an optional field required is `/v2`, served
   alongside `/v1` for at least six months.
2. **Decoders are lenient.** Unknown keys are ignored. Unknown open-enum values are kept. Unknown
   event types decode to `.unknown` and are dropped. Unknown `IslandAction` kinds become `.other`.
   An unknown `IslandRisk` is treated as destructive. A missing optional field means "this Mac
   doesn't know", never false.
3. **Capabilities, not versions, gate features.** The phone shows a feature only when `Hello`
   lists its capability; otherwise it shows "Update Side A on your Mac to …". The phone sends its
   own capabilities in `hello` and `DeviceInfo`; the Mac uses them to skip sending what the phone
   can't use (e.g. no `transcript.*` to a phone without `transcript.stream`), never to change the
   shape of a type.
4. **Hard floors are rare.** `Hello.minClientBuild` makes the phone show "Update Side A Remote"
   and stop; the phone carries its own `minMacBuild`. Each is raised only for a security fix.
   Requests from a phone below the floor get 426 `upgrade_client`.
5. **Fixtures freeze.** A fixture file, once in a release, is never edited (see Test plan). A
   change that breaks an old fixture's decode breaks rule 1.
6. **Server-computed text.** `headline`, `detail`, `title`, `summary` and `abilities` come from the
   Mac so an older phone shows new cases correctly without knowing them.

## Client sync (SideARemoteKit)

The stream is for speed, the paged fetch is the truth (Paseo's model), and every mutation goes
through an outbox with an idempotency key (Happy's model).

```swift
public struct Endpoint: Sendable, Hashable, Codable {
    public let macID: String
    public let baseURL: URL                  // https://100.101.102.103:47800 (or the MagicDNS name)
    public let alternates: [URL]             // other addresses from pairing (MagicDNS, LAN), tried in order
    public let serverKeyHash: String         // pinned SPKI SHA-256, base64url; every connection checks it
    public let name: String
}

public protocol CredentialStore: Sendable {   // keychain group shared with the extensions
    func token(for macID: String) async throws -> String?
    func setToken(_ token: String?, for macID: String) async throws
}

public enum Connection: Sendable, Equatable {
    case idle, connecting, live(since: Timestamp)
    case offline(retryAt: Timestamp, reason: String, cause: Cause)   // cause: .unknown, .macAsleep, .relayRefused, .localNetworkOff, …
    case unpaired, needsUpdate(mac: Bool), keyChanged
}

/// Everything the UI shows for one Mac, value-typed so it crosses actors freely.
public struct RemoteState: Sendable, Equatable {
    public var hello: Hello?
    public var connection: Connection
    public var epoch: String?
    public var seq: Int
    public var sessions: [SessionKey: RemoteSession]
    public var finished: [SessionKey: FinishedSession]
    public var requests: [RequestID: RemoteRequest]   // open only; resolutions apply removals
    public var resolved: [RequestID: RequestResolution]   // last 50, for "Answered on Mac"
    public var hosted: [String: HostedSession]
    public var accounts: [String: RemoteAccount]
    public var sliceSeq: [Slice: Int]        // freshness of each slice refreshed over REST; never moves `seq`
    public var outcomes: [String: OutboxOutcome]   // outbox item id → how it ended (done, answeredElsewhere, unknown, failed)
    public var pending: [Outbox.Item]        // optimistic: answers and replies not yet confirmed
}

public enum Slice: String, Sendable, Codable { case requests, accounts }

public actor SyncEngine {
    public init(endpoint: Endpoint, credentials: CredentialStore, outbox: Outbox,
                transport: Transport = URLSessionTransport())   // pins endpoint.serverKeyHash in its delegate

    public func start()
    public func stop()
    public var state: RemoteState { get }
    public nonisolated var updates: AsyncStream<RemoteState> { get }   // coalesced, at most every 16 ms

    // Presence (drives push suppression).
    public func setForeground(_ foreground: Bool)
    public func setViewing(_ session: SessionKey?)

    // Transcripts.
    public func transcript(_ session: SessionKey) -> TranscriptFeed
    public func message(_ session: SessionKey, seq: Int) async throws -> TranscriptMessage

    // Mutations: enqueue, return at once with the item; results arrive through `updates`.
    @discardableResult public func answer(_ request: RequestID, _ answer: RemoteAnswer) async -> Outbox.Item
    @discardableResult public func reply(_ session: SessionKey, _ reply: RemoteReply) async -> Outbox.Item
    @discardableResult public func interrupt(_ session: SessionKey) async -> Outbox.Item
    public func startHosted(_ start: StartHosted) async throws -> HostedSession   // not queued; needs the Mac now
    public func upload(_ data: Data, mime: String) async throws -> Upload

    public func refresh() async throws       // GET /v1/state, replaces state wholesale
}

/// One session's transcript: a window of messages kept correct against the paged API.
public actor TranscriptFeed {
    public nonisolated var updates: AsyncStream<TranscriptWindow> { get }
    public func loadLatest() async throws
    public func loadEarlier() async throws
    public func close()                      // unsubscribes
}

public struct TranscriptWindow: Sendable, Equatable {
    public var generation: String
    public var messages: [TranscriptMessage] // contiguous by seq
    public var hasEarlier: Bool
    public var repairing: Bool
}

public protocol Transport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func socket(_ request: URLRequest) -> any SocketConnection
}
```

### State rules

Every transition the engine and the outbox make today, and the test that pins it, is in
[sync-state-machine.md](sync-state-machine.md).

- `start()` calls `GET /v1/hello` and beside it opens `/v1/ws/events` with the stored `epoch` and `seq`; nothing is read from
  the socket until the hello has said to go on.
  A `snapshot` (or `GET /v1/state`) replaces `sessions`, `finished`, `requests`, `hosted` and
  `accounts` wholesale and sets `epoch` and `seq`.
- **The global `seq` advances only two ways:** applying the next contiguous event (`seq + 1`, same
  epoch), or taking a complete `StateSnapshot`. Nothing else moves it. A gap closes and reopens
  the socket with the old `seq` (the server repairs from the ring or a snapshot).
- A REST list (`/v1/sessions`, `/v1/accounts`, …) refreshes only its slice: if its `seq` is newer
  than both `seq` and that slice's `sliceSeq` (same epoch), it replaces the slice and records
  `sliceSeq[slice]`; it never changes `seq`. Events with `seq ≤ sliceSeq[slice]` for that slice
  are then skipped as already reflected. So refreshing accounts while disconnected can't make the
  next connect skip a request event that came before it. A `request.resolve` is never skipped: the
  list says which requests are open, not who answered one or that an answer still queued lost.
- On `request.resolve` the request moves to `resolved`; if an outbox answer for it is pending and
  the resolution isn't from this device, the item is dropped and the UI shows "Answered on Mac" or
  "Answered in the terminal".

### Transcript gap repair

For each open `TranscriptFeed`, with `last` the highest contiguous `seq` held and `cursor` the
latest opaque `after` cursor received (from a page or a delta; never built by the client):

```
on open:            page = GET transcript (latest page); cursor = page.after; subscribe {session: cursor}
on append(d):       if d.generation differs -> reset
                    if d.messages.first.seq <= last + 1 -> merge by seq (replace overlaps), advance last,
                                                             cursor = d.cursor
                    else -> repair
on replace(d):      replace held messages with the same seq; ignore seqs not held; cursor = d.cursor
on reset:           drop the window, GET latest page, cursor = page.after, resubscribe
repair:             repairing = true; buffer incoming deltas
                    loop: page = GET transcript?after=cursor
                          if page.reset -> reset
                          merge page.messages and page.replaced; cursor = page.after
                          if !page.hasMoreAfter break
                    apply buffered deltas with seq > last; repairing = false
on reconnect:       resubscribe with cursor (the server sends new rows, revised rows, or reset)
```

The phone paces assistant text in on screen (Paseo's reveal); that is a view concern and never
changes the window.

### Outbox

```swift
public actor Outbox {
    public struct Item: Codable, Sendable, Identifiable, Equatable {
        public let id: String                // also the Idempotency-Key
        public let macID: String
        public let method: String
        public let path: String
        public let body: Data
        public let createdAt: Timestamp
        public var attempts: Int
        public var lastError: APIError?
        public let expiresAt: Timestamp      // answers: 24 h; replies: 12 h; interrupts: 2 min; Take Back: 10 min
    }
    public init(file: URL) throws            // the App Group SQLite database, shared by the app, extensions and App Intents
    public func enqueue(_ item: Item) async
    public func items(for macID: String) async -> [Item]
    public func remove(_ id: String) async
}
```

- **Cross-process storage.** The app, the notification action handler, the Content Extension and
  App Intents can each run at once, and an actor protects only its own process. So the outbox is
  a table in `shared.sqlite` in the App Group (WAL mode), and every read-modify-write (enqueue,
  claim for sending, record an attempt, remove) is one short `BEGIN IMMEDIATE … COMMIT`
  transaction. No transaction is ever held across an `await` or into suspension (an app holding
  a lock in a shared container when suspended is killed). A sender claims an item by setting
  `claimedBy`/`claimedAt` in that transaction, so two processes never post the same item at
  once; a claim older than 30 s is free again. The widget snapshot and the decrypted request
  cache live in the same database under the same rule.
- A notification action or App Intent that can't reach the Mac within 10 seconds leaves its item
  for the app. A reply is the exception: its signature lasts two minutes, so its item goes and its
  `ReplyFlight` stays as `waiting`, unsigned, for the app to sign and send once it reaches the
  Mac. A typed question answer goes into the session's field instead.
- Drained in order per Mac while connected; answers first. Backoff as for sockets.
- 2xx or an `Idempotent-Replay`: done. 409 `already_resolved`: done, shown as answered elsewhere.
  An error with `retryable: true` (429, 503, `in_progress`) or a network error: retried with
  backoff until `expiresAt`, then dropped with "Not delivered". 409 `outcome_unknown`: stopped,
  never retried, shown as "May not have reached the Mac" with the session to check. Any other
  error: dropped, shown on the row it came from. 401: stop draining, show "Pair again".
- Items are applied optimistically: an answered request is hidden from `requests` while its item
  is pending and comes back with an error if the item fails.
- A reply keeps one key for its 12 hours, inside the Mac's 24 h idempotency record, so any resend
  of one that landed is a replay. Its signature (±120 s) may run out in the queue: the Mac refuses
  that before running anything (401 `confirm_invalid`), and the app signs it again under a new key.
  A reply typed while the Mac is out of reach isn't queued at all until the link is back (ios-app,
  Composer); it then goes signed, unless its session ended (404 `session_not_found` would say the
  same) or moved to another turn.

## Test plan

### Shared fixtures

`Packages/SideAProtocol/Sources/SideAProtocolFixtures/Fixtures/v1/` holds one JSON file per type and variant, named
`<Type>.<variant>.json` (`RemoteRequest.question-multi.json`, `IslandAction.patch.json`,
`ServerEvent.transcript-replace.json`, `APIError.already-resolved.json`, …). The
`SideAProtocolFixtures` target exposes them:

```swift
public enum Fixtures {
    public static func data(_ name: String, version: String = "v1") throws -> Data
    public static func names(version: String = "v1") -> [String]
}
```

- **Round trip** (`SideAProtocolTests`): every fixture decodes into its type, re-encodes with
  `.sortedKeys`, and equals the file's canonical form byte for byte. A test fails when a fixture
  exists for no type or a wire type has no fixture.
- **Every case**: each `IslandAction` case, each `RemoteAnswer` case, each `ServerEvent` and
  `ClientMessage` case, each `TermControl` case.
- **Forward compatibility**: `Fixtures/v1/future/` holds the same objects with extra keys, unknown
  open-enum values, an unknown action kind, an unknown event type and an unknown risk; all decode,
  with `.other`, `.unknown` and `.destructive` where expected.
- **Frozen**: `Fixtures/v1/MANIFEST` lists the SHA-256 of every fixture. CI fails if a listed file
  changed or disappeared; new files are appended. At each release the fixtures are also checked
  against the previous release tag's decoders (CI checks out the tag's package and decodes the
  current fixtures with it), which is what a phone that hasn't updated will do.

### Mac (`SideATests`)

- **Builders**: `RemoteRequest(pending:)` from the island's preview request and real hook
  messages already in `IslandTests` matches the fixtures; `RemoteSession(live:island:hosted:)`
  for working, waiting, finished, Codex and headless sessions, including `abilities`.
- **Answer mapping**: each `RemoteAnswer` against a request fixture produces the exact
  `IslandAnswer.line` the island produces today (questions joined with ", ", `acceptEdits` adds the
  `setMode` rule, `always` sends the stored rule). Each 422 reason has a case.
- **Server contract**: `RemoteServer` on a random port with a test TLS identity and fake stores;
  the test client pins its key, and a client pinning another key fails the handshake. Missing and
  revoked tokens give 401; idempotent replay returns the same body with `Idempotent-Replay`; a
  replay after a new `RemoteServer` on the same idempotency database still replays; a `started`
  record from a previous process gives 409 `outcome_unknown` and the handler doesn't run; a
  second answer gives 409 with the first resolution; cursor paging walks a transcript in both
  directions; `after` with an old revision returns the revised rows in `replaced`; a rebuilt view
  gives `reset: true`; `hello` works without a token; the WebSocket upgrade on the REST port
  routes `/v1/ws/events` and `/v1/ws/term/{name}` by path.
- **Pairing**: the comparison code from `PairingTranscript` fixtures matches on both sides; a
  second right-code attempt voids both with 409 `code_busy`; `wait` returns 403 `declined` on
  Cancel and timeout; the token has the `sa1_` form.
- **Delivery table**: every cell of the table, against fake island and hosted stores; a
  follow-up with a stale `turnID` is 409 `turn_changed` and wakes nothing.
- **Events**: replay from the ring vs snapshot at the boundary (500 events, 10 minutes, new
  epoch); an overflowing slow client is closed with 4008; presence expires after 45 seconds.
- **Terminal**: a resent input frame after reconnect is applied once; a gap closes with 4422;
  after a server restart `ready` carries the new epoch, and after 120 s `applied` is nil.
- **Bridge**: `sessions.py show --after` output fixtures under `tests/fixtures/remote/` decode
  into `TranscriptPage` through the builder (Python tests check the bridge side of the same files).
- **Call setup** (`CallSetupTests`): a key is taken only under the confirm key over that key (the unlock key, another
  key's, another purpose's or a settings signature refused, an old device without keys told to pair again, a replay
  refused); a key OpenAI refuses is never saved, and says whether it was wrong, out of credit or not allowed; a key checked
  after the phone gave up, or sent by a phone unpaired meanwhile, is not saved; a linked computer can't set or remove
  it; only the confirm key removes it; a key sent through the real server is in no file of the on-disk idempotency
  store and no log line; settings round-trip, and turning on needs a key and the confirm key; a sample is made once and
  kept, in memory too; the Mac's own Settings show a key sent from the phone. `LiveVoiceSampleTests`: a live voice's
  sample over a fake primary WebSocket (the start message's model, voice, format and `store: false`, the word-for-word
  instruction, silence streamed, the session closed, the key only in the handshake), a refusal naming the voice, a
  voice that never begins (ended about 6 s after it was asked, not at the cap), a session hung up by its id whenever
  it ends without `session.closed` (the socket dropped, a late start, the Mac going to sleep), the cap kept by time
  even when the loop's turns run slow, 12 s of audio at most, AAC encoding, one session at a time, 12 an hour and 36 a
  day across a relaunch, a failed voice resting for an hour unless retried, and nothing made while a call is on.
  `CallSetupTests` also: a live sample is made only under the unlock key over its own voice and ask, and served
  without one once made; a linked computer can't turn calls on.

### Client (`SideARemoteKitTests`)

A scripted `Transport` fake plays REST responses and socket frames.

- Snapshot then events; a seq jump causes a reconnect with `lastSeq`; an epoch change causes a
  snapshot.
- Transcript repair: a delta after a gap triggers `after` fetches until `hasMoreAfter` is false,
  buffered deltas apply once, nothing is duplicated; `transcript.reset` and 410 restart the window.
- Outbox: items survive a new `Outbox` on the same database; two `Outbox` instances (standing in
  for two processes) enqueueing at once lose nothing; a claimed item isn't sent twice; 409 drops
  with "answered elsewhere"; 503 and `in_progress` retry with backoff until `expiresAt`;
  `outcome_unknown` stops without a retry; the same `Idempotency-Key` goes out on every attempt.
- State: a REST slice refresh newer than `seq` doesn't move `seq`, and the next replay still
  applies an earlier event of another slice.
- Terminal: a `ready` with another epoch or `applied: nil` discards unacked frames and raises the
  notice; nothing is resent.
- Close codes map to the right `Connection` state (4401 → `.unpaired`, 4426 → `.needsUpdate`).

## Open questions

1. **Question drafts across devices.** The island keeps half-answered forms per request; the
   phone keeps its own. Sharing drafts (a `PUT /v1/requests/{rid}/draft` and a `request.draft`
   event) is left out of v1.
2. **Slash commands through a Stop hook.** Whether `/model …` sent as a follow-up wakes Claude Code
   as a command or as plain text. Until checked, `/model` and `/effort` are offered only where Side A
   can read the screen: hosted sessions and ones in the user's own tmux.
3. **Session keys that change.** `/clear` gives a session a new conversation id under the same
   process. The spec replaces the row (`session.remove{replacedBy}`); the phone could instead keep
   the row and show the history as a fold. Decide with the transcript design.
4. **Multiple Macs.** Everything above is per Mac (`macID` on `Endpoint` and outbox items). Whether
   the Sessions tab merges several Macs in M0 or later is a UI decision; the protocol allows both.
5. **ATS with a pinned self-signed key on an IP literal.** The plan is no ATS exception: the
   `URLSession` delegate does the pin check and accepts the trust itself. Confirm on iOS 26 that
   this works for `https://100.x.y.z:47800` and for `URLSessionWebSocketTask` on the same session
   before M0; the fallback is a narrow `NSExceptionDomains` entry, which an IP literal can't use,
   so it matters.
6. **Codex while busy** is settled (hosting open question 7): `auto` to a working hosted Codex session
   is typed and steers the turn, and `followUp` or `submit: queue` waits in Codex's own queue.

## Workspace upgrade extensions (additive, capability-gated)

Each capability below is advertised in `Hello.capabilities` and gates its routes and optional `RemoteSession` fields (omitted when absent, never `null`):

- `sessions.changes`: `GET /v1/sessions/{id}/changes?scope=turn|uncommitted|branch|commit[&commit=<sha>]` and `POST /v1/sessions/{id}/review-state` (`SessionChanges`, `DiffReviewState`). In the last three scopes a file `FileReads` would refuse has no `hunks` and 0 `additions` and `deletions`.
- `pullRequests.details`: `GET /v1/sessions/{id}/pr` (`PullRequestDetails`, cached 45 s per PR URL).
- `quickCommands`: `GET /v1/quick-commands[?session=<id>]` and `POST /v1/quick-commands` (`QuickCommandsList`).
- `sessions.tree`: `GET /v1/sessions/{id}/tree[?dir=<rel>]` (`DirectoryListing`, sandboxed to the session's folder; what `FileReads` would refuse is not listed, and asking for such a folder is 403 `file_refused`).
- `sessions.cache`: optional `RemoteSession.cache` (`PromptCacheInfo`).
- `sessions.lineage`: optional `RemoteSession.parentSessionID` and `RemoteSession.subagents`.
- `sessions.checkpoints`: optional `RemoteSession.checkpoint` and `POST /v1/sessions/{id}/checkpoint`.
- `attention.sync`: optional `RemoteSession.unread`, `RemoteSession.muted`, `POST /v1/sessions/{id}/read` (server clamps `viewedAt` to current time), and `POST /v1/sessions/{id}/mute` (`MuteRequest`).
- `doctor`: `GET /v1/doctor` (`DoctorReport`).
- `hosted.baseBranch`: optional `StartHosted.baseBranch` (selects a base branch when starting a hosted worktree; omitted when `nil`).
