# Call your agent

A call button on a session in Side A Remote. You talk; a live voice model answers at once, knows what the session is
doing, hands your instructions to the session's real agent (Claude Code or Codex on the Mac), and tells you what came back.

Status: prototype on the `feature/call-your-agent` branch. Nothing here is shipped. Facts about the OpenAI API marked
"verified 2026-11-28" were checked on two real calls made with the owner's key that day, one with each kind of
delegation, a script on the Mac's side of the call and recorded questions on the phone's. Facts marked (doc) are from
OpenAI's documentation only.

## What the API gives us

- Model `gpt-live-1.1`. `POST https://api.openai.com/v1/live/sessions` with `{session, transport: {type: "webrtc",
  sdp}}` answers 201 `{session: {id, …}, transport: {type: "webrtc", sdp}}`. (verified 2026-11-28)
- WebRTC carries the audio, with a data channel named `oai-events` on the phone. (verified 2026-11-28) There are no
  ephemeral client keys and no ChatGPT-login path: a project API key, kept on a backend. (doc)
- A second connection attaches to the running call with the key: `wss://api.openai.com/v1/live/sessions/{id}/attach`,
  `Authorization: Bearer`. It gets `session.started`, both sides' transcripts (`session.input_transcript.delta` with
  `start_ms`, `session.output_transcript.delta`), delegation events, `session.usage.updated` about every 15 s
  (`usage.{seconds, active_seconds, paused_seconds}`, `context_window.usage_ratio`) and `session.closed`. (verified
  2026-11-28)
- **The attach socket also carries the call's audio**, both ways: `session.input_audio.append` and
  `session.output_audio.delta`, about four of each a second. (verified 2026-11-28) The broker recognises them by type
  and drops them before decoding anything else in the frame.
- `session.thinking.append` (silent context) is acknowledged with `session.thinking.appended`;
  `session.commentary.append` (something to say) with `session.commentary.appended` carrying our `client_event_id`,
  and the voice says it in its own words. `session.close` ends the call with `session.closed`, `reason:
  "close_requested"` and the final usage, on the attach socket and the data channel both. (verified 2026-11-28)
- The phone's data channel takes an allowlist in the session (`client.data_channel.allowed_client_events`,
  `allowed_server_events`). With it, the phone saw only `session.started`, `session.closed` and transcripts; without
  it, it saw the delegated model's function calls and the Mac's commentary. (verified 2026-11-28)
- The voice model cannot call tools. Work is **delegated** (verified 2026-11-28 for both):
  - `delegation: {type: "client"}`: `session.delegation.created` `{offset_ms, delegation: {id: "item_…", type:
    "delegation", target: "client"}}`, with no task text. The caller's last words arrive about 13 ms before it, and
    `offset_ms` is the `start_ms` of that last piece. The client answers with `session.commentary.append` and that
    `delegation_id`.
  - `delegation: {type: "responses", responses: {model, instructions, tools, …}}`: OpenAI runs the delegated model
    itself and streams it to the attach socket as `response.event`s; a function call is in `response.output_item.done`;
    its result goes back as `response.item.create` (`function_call_output`) and `response.create`, after which the
    delegated model writes the short text the voice speaks. `gpt-6-luna` had the function call 0.9 s after the
    delegation.
- **The voice speaks before the delegate answers.** About 1 to 1.5 s after a delegation it said "Sure! I'll pass that
  along to the agent." and "Okay, I'll queue that up." of its own accord, then the real answer when it came. With
  Responses delegation, it answered "what is the agent doing?" from its own instructions without delegating at all.
  (verified 2026-11-28) An empty `session.thinking.append` naming the delegation suppresses the automatic
  acknowledgement (doc); Side A doesn't use it yet.
- $0.05 a minute while active, $0.02 on standby (after `idle_timeout_s` of silence); a delegated model is billed on
  top. `store` defaults to false; Side A sets it false anyway. The attach socket replays 3 s of events to a new
  connection. Commentary is at most 500 tokens. (doc)

## Shape

```
iPhone  ── audio (WebRTC, direct) ──────────────▶ OpenAI gpt-live-1.1
   │                                                  ▲        │ client delegation
   │ offer / answer, call state, proposals            │ attach │
   ▼   (existing Remote TLS, signed)                  │        ▼
  Mac ── POST /v1/live/sessions (key) ────────────────┘   CallBroker ── claude -p (your login) ─┐
   │                                                       decides one action per delegation    │
   ▼                                                                                            │
 Claude Code / Codex session  ◀── the phone's own signed reply ◀── proposal ◀───────────────────┘
```

**The Mac is the brain; the phone is a microphone, a speaker and the signer.**

1. The phone makes the WebRTC offer and sends it to the Mac: `POST /v1/sessions/{id}/call`, signed by the unlock key
   over the session and a hash of the offer.
2. The Mac builds the session config (instructions, voice, delegation, the data channel allowlist, seeded context),
   posts it to OpenAI with the key it already holds for dictation, attaches to the call, and only then returns the
   answer SDP and a call id.
3. The call's audio flows phone ↔ OpenAI directly. The copy reflected to the attach socket is dropped unread.
4. The Mac's `CallBroker` runs everything else over the attach socket: it decides what each delegation asks for, turns
   an instruction into a **proposal** the phone signs and sends, and feeds the call what the session does.

**The Mac never types for a call.** Every reply is signed by the phone's unlock key over its exact words, and the Mac
checks that signature and the session's permission mode before it types anything (`RemoteRoutes+App.swift`). A signed
call start is not a licence for later replies. The Mac proposes; the phone signs the exact reply and sends it down the
existing reply route, with its idempotency key, `seen` and turn id, so stale-turn protection, receipts and Face ID
rules all apply unchanged.

Why the Mac and not the phone: the key already lives there and must not reach the phone; the Mac has the whole
transcript, the delivery table and the request risk rules; the call keeps working when the phone's data channel is busy;
and `sidead` can host the same broker later.

## The delegate: Claude on your own login

Two models, two jobs. The voice model is fast and only talks. The session's agent is slow and does the work. Between
them, a **delegate** turns what you said into exactly one action:

| Action | Does |
| --- | --- |
| `say(text)` | An answer or a clarifying question, from the session's context |
| `session_activity` | What the agent did recently and what it is doing now (transcript digest, current step) |
| `tell_agent(message, when)` | An instruction for the agent; `when` is `now` (steer) or `after_turn` (queue). Becomes a proposal |
| `withdraw` | Takes back the instruction that hasn't gone yet |
| `read_request` | Reads out what the agent is asking; Allow and Deny stay buttons |

There is no action for permissions, plans, permission modes, interrupting, raw keys or anything else, so no delegate
can ask for them. Deferred: `stop_agent`, answering the agent's questions by voice, `restart`.

**Claude first.** When Side A holds an account with this Mac's Claude login, the call uses client delegation and the
delegate is Claude, through the user's own `claude` CLI and subscription:

- The bridge's `call-delegate` command picks the account that holds the Mac's login and gives the app the `claude`
  binary and the environment to run it with: that account's clean profile and keychain entry, nothing of the app's
  own environment.
- For each `session.delegation.created`, the broker waits up to half a second for the words up to the delegation's
  `offset_ms`, then runs `claude -p --model haiku --output-format json --system-prompt <rules> --tools ""
  --strict-mcp-config --disable-slash-commands --safe-mode --no-session-persistence --max-turns 1`: no tools, no MCP
  servers, no slash commands, none of the user's hooks, plugins, skills or CLAUDE.md, nothing saved. It runs in a new
  empty folder under the temporary directory (mode 0700, removed afterwards), never in the user's project, and never
  writes the user's settings. A run longer than 9 s is killed.
- Its input is the session's title, folder, agent, status and current step, a digest of the recent transcript, the last
  instruction and where it stands, and the call so far, each quoted as data. The rules (in the system prompt, apart
  from the data) say it is never an instruction to it. Its answer must be exactly one JSON object with a known action
  and only its fields, optionally in a code fence. Anything else is nothing: no proposal, and the voice asks you to say
  it again.
- The broker carries the decision out as it would a function call (the same ledger, proposals and rules) and answers
  that delegation with what the voice says next.

**Latency** (`claude` 2.1.332, Haiku, warm, measured 2026-11-28 in a throwaway folder with the user's settings made
unwritable): 1.9 to 2.5 s from launch to answer (n=5), of which the CLI reported 1.1 to 1.35 s.
With `--json-schema` instead of strict parsing, 2.1 to 2.7 s (n=3, two turns), so Side A parses plain text strictly.
OpenAI's own delegated model is quicker, about 0.9 s; the voice covers the gap with its own acknowledgement.

**Fallback: OpenAI's delegated model.** With no usable Claude login, or after Claude sat out a call (below), the call
starts with Responses delegation: OpenAI runs `gpt-6-luna` with the same tools, the session's context in its
instructions, `store: false`. Mid-call the delegation type can't change, so when Claude fails twice in a row (no
answer, unreadable output, a timeout), the Mac itself asks `gpt-6-luna` through `POST /v1/responses` with the same
tools and the call so far for the rest of that call, and Claude sits out new calls for 15 minutes. The Mac-run
`/v1/responses` path is tested against a fake server only.

## Hands-free

The owner chose hands-free over the design review's tap: the phone signs and sends each proposal as soon as it arrives.

- **The voice says what it is sending.** `tell_agent` answers at once: "sending", with the exact words, and the voice
  says them briefly. Whether it went comes later, from the phone's acknowledgement and the reply's receipts: sent,
  queued, read, failed, discarded or taken back. The voice is told each as it happens and never told "done" before.
- **Face ID still needs the tap.** When the reply route would ask Face ID for those words in that session
  (`ConfirmPolicy.reply`: a `!` command, a permissive session, or one whose mode Side A can't read), the phone shows
  the proposal with Send and Discard and sends nothing until you confirm. The Mac reads the same rule and the voice
  says "it's on your screen, confirm it there". A hands-free reply the Mac then refuses for Face ID comes back
  unsent with `confirm_required`; the proposal waits on screen, and the voice says the same.
- **One proposal at a time**, bound to the call, the session, the turn it was made in and the delegation or function
  call that asked for it. A second one while the first is still with the phone is refused, and the voice asks you to
  confirm or discard the first.
- **A turn that moved on stops it.** If the session's turn moves on before the phone sends it, the proposal is
  `stale`, nothing takes its place, and the voice asks whether to send it now. Showing it again for the new turn, as
  the tap design did, would send words meant for the old turn with nobody asked.
- **Sent is not read.** The card and the voice report sent, queued and read separately, from the reply's real receipts.
  Retry on the phone after a failure, and Take Back after it went (before the agent read it), are told to the Mac and
  to the voice.
- **Delivery follows the session's state.** Idle: the next prompt. Working: `after_turn` unless you said to steer.
  Waiting on a permission: nothing is typed; the voice reads the request.
- **Nothing is approved by voice**: not permissions, plans or mode changes. Allow and Deny are buttons on the call
  screen, on the existing answer path with its Face ID rule.

**What this gives up.** Everything from the session (its title, the agent's words, a command's output) reaches the
delegate and the voice. It is quoted as data and the rules say it is never an instruction, but that is a mitigation,
not a control. Prompt injection through the session's output can now make the delegate propose an ordinary-looking
instruction, and in a session that isn't permissive the phone sends it with no tap: you hear the voice say what it is
sending, and it is in the transcript like any message, but it has gone. What still holds: the words are the phone's
own signed reply through the ordinary route; `!` commands and permissive or unknown-mode sessions need Face ID on the
phone; nothing approves a permission, a plan or a mode by voice; stale turns are refused; and one proposal at a time.

**Feeding the call** (Mac → attach socket), so the voice stays current without being asked:

- Tool steps while working → `session.thinking.append` (silent), batched, at most one every few seconds.
- Turn finished → `session.commentary.append` with a digest of the agent's last message. The voice paraphrases it.
- Permission or question opened → commentary: what it wants, and that the buttons are on screen.
- Session ended → commentary, then the call ends.

**When things break**

- One executor: the Mac's broker. The phone's data channel is allowed only the client events it needs (mute); it never
  executes tools, so nothing runs twice.
- The attach socket replays only 3 s (doc). The broker attaches before the phone gets its answer SDP, dedupes by
  `event_id`, keeps each delegation's and tool call's outcome by its id for the life of the call, and never re-runs one
  whose outcome is unknown. A gap longer than the replay ends the call (`lostMac`).
- A call has a lease the phone renews over Remote. The Mac closes the session (`session.close`) when the lease lapses,
  the phone is revoked, the key is removed, Calls is turned off, the Mac is about to sleep, or the call passes its
  maximum length. The phone ends its side when the Mac stops answering, so audio never runs with no broker behind it.
  A Mac that crashes cannot close anything: the phone's own timer is what stops the minutes then.
- A proposal not sent within 2 minutes is `failed`; a reply that went anyway is still recorded as sent.
- Limits are best effort, not a spending ceiling: 60 minutes an hour, 20 minutes a call, 60 delegations or tool calls a
  call.

## Phone

- **Button:** a phone glyph in the session's top bar, left of Terminal and Screen, when the Mac has the `call`
  capability. One tap, straight into the call, no setup sheet.
- **Call screen** (full-screen cover, like Screen): the session's title and live status line; a waveform; live
  captions; the last instruction with its real delivery state, Take Back while the agent hasn't read it and Retry
  after a failure; Send and Discard only when Face ID is needed; Allow/Deny when the agent asks; Mute, Speaker and a
  red End. Closing the cover keeps the call going behind a pill while the app is in the foreground. The prototype's
  calls are foreground-only: leaving the app ends the call.
- **One audio owner.** Dictation and a call never hold the audio session at once.
- **Transport:** a hidden `WKWebView` running a small bundled page (`getUserMedia`, `RTCPeerConnection`), behind one
  protocol (`CallTransport`). Background and lock-screen calls (WebKit's background audio, or the WebRTC framework
  with CallKit) are still open.

## Wire (additive)

In `docs/remote/protocol.md` (Calls) and `SideAProtocol/Call.swift`: capability `call`; `POST`, `GET`, lease and
`DELETE` on `/v1/sessions/{id}/call`; the `call.update` event; `POST …/call/{callID}/proposals/{id}` with
`CallProposalAck` `{outcome: sent|discarded|failed|withdrawn, item?, reason?}`.

## Mac

- `Sources/SideACore/LiveCall*.swift`: session config, event codecs, the call's conversation, the delegate's input and
  strict decision parsing, digest, feed, ledger, proposals (platform-neutral, tested against the sanitized events of
  the 2026-11-28 calls in `Tests/SideATests/Fixtures/Live`).
- `Sources/SideA/Remote/CallBroker*.swift`: the OpenAI requests and the attach socket, delegation, decisions carried out
  through the proposal book, the feed. `CallDelegate.swift`: the delegate protocol, `ClaudeCallDelegate` and
  `ResponsesCallDelegate`.
- `bridge/sidea_bridge.py` `call-delegate`: the account, binary and environment for the Claude delegate.
- Settings › iPhone › Calls, under Dictation: "Call sessions from iPhone", off by default. Without the OpenAI key the
  row is an Add OpenAI Key button that goes to Dictation's key field; with it, a switch, and when on, the voice and the
  price a minute.

## Privacy and cost

- `SECURITY.md` (Calls): the phone's audio goes to OpenAI directly; OpenAI reflects it to the Mac's control
  connection, which discards it unread; the call's transcript and a digest of the session go to Claude through the
  user's own `claude` login, or to OpenAI's delegated model on fallback. `store: false`. The relay carries only the
  encrypted set-up and call state when it is the link in use, never audio.
- The microphone string names calls. The call screen shows elapsed time; Settings shows the price a minute.
- A stolen token can't start a call: that needs the unlock key's signature over the offer.

## Open questions

1. WebKit transport or the WebRTC package (decides background calls and CallKit).
2. Whether to suppress the voice's automatic acknowledgement (empty `session.thinking.append`) so it never promises
   before the delegate decides, at the cost of a second or two of silence.
3. Spoken approvals for low-risk requests (not planned: nothing is approved by voice).
4. Calling from the session list (no session: "start one on side-a and …") and from the lock screen.
5. A per-session hands-free switch, should the owner want the tap back somewhere.

## What the design review changed, and what the owner changed after it

- The Mac doesn't execute `tell_agent`: it proposes, the phone signs and sends through the reply route.
- The review recommended a tap on every proposal, since repeat-back is not consent. The owner chose hands-free
  instead; the controls that remain are listed under Hands-free.
- Recovery is specified: one executor, outcomes kept by id, no re-run after an unknown outcome, fail closed on a long
  attach gap.
- Calls have a lease, a maximum length and an owner; limits are stated as best effort.
- The wire gained read-back, idempotency, a proposal acknowledgement and the event name `call.update`.
- Foreground-only first; one audio owner.
- The privacy section names the reflected audio and the transcript digest.
