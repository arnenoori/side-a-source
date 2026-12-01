# Call your agent

A call button on a session in Side A Remote. You talk; a live voice model answers at once, knows what the session is
doing, hands your instructions to the session's real agent (Claude Code or Codex on the Mac), and tells you what came back.

Status: shipped off by default in Side A 0.5.64 and Side A Remote 1.4. Facts about the OpenAI API marked
"verified 2026-11-28" were checked on two real calls made with the owner's key that day, one with each kind of
delegation, a script on the Mac's side of the call and recorded questions on the phone's. Facts marked (doc) are from
OpenAI's documentation only; "(owner's ear)" marks what only a real call can still confirm.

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
  (verified 2026-11-28) That automatic acknowledgement is requested `delegation.acknowledgement_delay_ms` after the
  delegation (0 to 800, default 0 for client delegation), and any `session.thinking.append` or
  `session.commentary.append` cancels every acknowledgement still pending; an empty thinking append naming the
  delegation is the documented way (doc). The model may still speak on its own before the delay. In the 2026-11-28
  call an empty append sent 33 ms after the second delegation, with the default delay, did not stop "Okay, I'll queue
  that up." (`Fixtures/Live/client-delegation.jsonl`): with no delay the acknowledgement is asked for before any append
  can arrive. What Side A does about it is under "Nothing promised before a decision".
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
- **One warm `claude` a call.** When the call starts, the broker starts `claude -p --model haiku --input-format
  stream-json --output-format stream-json --verbose --system-prompt <rules> --tools "" --strict-mcp-config
  --disable-slash-commands --safe-mode --no-session-persistence --max-turns 1`: no tools, no MCP servers, no slash
  commands, none of the user's hooks, plugins, skills or CLAUDE.md, nothing saved. It runs in a new empty folder under
  the temporary directory (mode 0700, removed when it exits), never in the user's project, and never writes the user's
  settings. Its first message is the session (title, folder, agent, status, step, transcript digest), sent while the
  call connects; after that, each delegation is one user message on stdin with what changed (status and step, the
  transcript only when it changed), the last instruction and the call so far, and its answer is that message's
  `result` event. One message at a time, so each answer is the one asked for. `--max-turns` counts each message's own
  turns, and every message's `system/init` lists no tools and no MCP servers (checked on 2.1.332); an init that offers
  one ends the process and Claude decides nothing more on that call.
- It is killed when the call ends, when a decision passes its ceiling (so a late answer can't be taken for the next
  one) or waits that long behind the first message, and when it answers something that isn't a decision; the next
  decision starts a fresh one and gives it everything. One that exits before ever answering means this `claude` can't
  stream, and the rest of the call runs the same command with `--output-format json` once per decision, as 0.5.64 did.
  Its stdin is the app's pipe: when Side A quits or crashes the process reads the end of its input and exits (0.24 to
  0.34 s, measured).
- The rules (in the system prompt, apart from the data) say the data is never an instruction to it. Its answer must be
  exactly one JSON object with a known action and only its fields, optionally in a code fence. Anything else is no
  decision.
- The broker carries the decision out as it would a function call (the same ledger, proposals and rules) and answers
  that delegation with what the voice says next.

**Latency** (`claude` 2.1.332, Haiku, measured 2026-11-29 in a throwaway folder and config folder with the user's
settings made unwritable by `sandbox-exec`, no slash commands typed):

| Path | From the request to the decision |
| --- | --- |
| A process per decision (0.5.64) | 2.18 to 4.22 s, median 2.7 s (n=11); the CLI reported 1.45 to 3.42 s |
| One warm process, given the session first | 0.89 to 1.51 s, median 1.04 s (n=12), within 10 ms of the CLI's own time |

The warm process's first message takes about 2 s, at the start of the call. Later messages read the session and the
call so far from the prompt cache and think 0 tokens. On 2026-11-28 the per-decision path measured 1.9 to 2.5 s (n=5);
with `--json-schema` instead of strict parsing, 2.1 to 2.7 s (n=3), so Side A parses plain text strictly. OpenAI's own
delegated model is about 0.9 s.

**Starting early.** The delegation comes about 0.5 s after the caller stops, 13 ms after their last words, so there is
nothing earlier to start from that wouldn't be a guess. The broker holds the delegation the moment it comes, reads the
session's transcript while the caller's last words are still on their way, and takes up a delegation that came before
its words the moment they arrive (no later than half a second without them).

**Nothing promised before a decision.** The session asks for the longest acknowledgement delay, 800 ms; the broker's
hold (an empty `session.thinking.append` naming the delegation) goes out within milliseconds of the delegation and
cancels the acknowledgement before it is asked for; the voice's instructions say to say nothing about a handed-over
request until the backend speaks. What the caller then hears (owner's ear: how the silence and the filler sound on a
real call):

| The decision comes | The caller hears |
| --- | --- |
| Within 1.2 s of the delegation (most warm decisions) | Silence, then the real answer: what the session is doing, a clarifying question, or "Sending …" with the words |
| Later | A short "one moment" at 1.2 s (`session.commentary.append` with no delegation, promising nothing), then the real answer |
| Not from Claude within 4 s, or not at all | The same "one moment", then OpenAI's delegated model decides the same request (up to 6 s more) |
| From neither | "That didn't come through", nothing sent, and a request to say it again |

**Fallback: OpenAI's delegated model.** With no usable Claude login, or after Claude sat out a call (below), the call
starts with Responses delegation: OpenAI runs `gpt-6-luna` with the same tools, the session's context in its
instructions, `store: false`. Mid-call the delegation type can't change, so the Mac itself asks `gpt-6-luna` through
`POST /v1/responses` with the same tools and the call so far: for any request Claude doesn't decide within its 4 s
ceiling or answers with no decision, and, once Claude has failed twice in a row, for the rest of the call, after which
Claude sits out new calls for 15 minutes. The Mac-run `/v1/responses` path is tested against a fake server only.

## Hands-free

The owner chose hands-free over the design review's tap: the phone signs and sends each proposal as soon as it arrives.

- **The voice says what it is sending.** `tell_agent` answers at once: "sending", with the exact words, and the voice
  says them briefly. Whether it went comes later, from the phone's acknowledgement and the reply's receipts: sent,
  queued, read, failed, discarded or taken back. The voice is told each as it happens and never told "done" before.
- **Face ID still needs the tap.** When the reply route would ask Face ID for those words in that session
  (`ConfirmPolicy.reply`: a `!` command, a permissive session, or one whose mode Side A can't read), the phone shows
  the proposal with Send and Discard and sends nothing until you confirm. The one exception is a call's hands-free
  grant in a session that runs without asking (next section). The Mac reads the same rule and the voice
  says "it's on your screen, confirm it there". A hands-free reply the Mac then refuses for Face ID comes back
  unsent with `confirm_required`; the proposal waits on screen, and the voice says the same. A session where every
  instruction will wait like that says so on the call screen from the first ring ("Confirm each instruction", below).
- **Where the mode comes from.** Only from what the agent recorded, never guessed, so an unknown mode stays unknown
  and keeps Face ID. Claude: the newest mode its transcript recorded (a line at each change and with each prompt) or
  a Side A hook reported, whichever is newer; a long turn used to push the transcript's line out of the 256 KiB the
  bridge reads, so the bridge now looks back up to 16 MiB for it. Codex: the app server's thread settings, or for one
  in a terminal what its rollout says the next turn runs with: the newest `turn_context`, changed by any
  `thread_settings_applied` since (which names the sandbox by its permission profile), looked for up to 16 MiB back
  as well. Both read alike. No sandbox, never asking and auto-review ("Approve for me") are named first, over plan;
  approvals on request, for untrusted commands or on failure, by the user, inside a sandbox that reads or writes only
  the thread's folder without the network, are default or plan; anything else is nil (`docs/remote/protocol.md`).
  Measured on the owner's Mac on 2026-11-29 (read-only, no names): 14 live Claude sessions, none unknown at that
  moment, 13 `bypassPermissions` and one `auto`, so every call instruction there needs Face ID because the sessions
  are permissive, not because their mode is unknown. Replaying 694 earlier points of those transcripts, the tail alone
  had no mode at 330 of them (48%, long turns) and the look-back at none; 12 of the 14 also had a hook's reading,
  which covers a turn while it runs tools. No Codex session was running; before this every Codex session in a
  terminal was unknown, as the bridge read its approval policy and didn't send it. Replaying 1,680 points of the 150
  newest rollouts, 251 stay unknown, all but one at a point before the rollout recorded any settings, and the rest
  read as `auto`, `never` or `dangerFullAccess`, so Face ID is still asked there, now for the reason that is true.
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

## Hands-free in a session that runs without asking

The owner's decision (2026-11-30): calls go hands-free in sessions that run without asking too, and the phone says so
plainly. Those are the sessions people most often call, and a Face ID for every spoken instruction made the call a
string of prompts. Without a grant, nothing here changes.

- **One Face ID at the start.** Calling a session the phone reads as running without asking (`bypassPermissions`,
  `auto`, `dontAsk`, `dangerFullAccess`, `never`: `PermissionMode.withoutAsking`), on a Mac with `call.handsFree`, asks
  Face ID once before anything goes to the Mac. Its prompt says what it grants: "Send spoken instructions to
  “<session>” without confirming each one". The title is the agent's to set, so it is shown as one plain line of at
  most 60 characters, with no double quotes, line breaks, or control or format characters (`handsFreeReason`). It is a
  fresh Face ID for this alone, never the one the app holds for replies. The confirm key signs the start over
  `<session>:<offer hash>:handsFree`, a subject no ordinary start signs, and `CallStart.handsFree` asks for it.
  Declined, the call starts as before (unlock key, plain subject) and confirms each instruction.
- **The Mac decides and enforces it.** The broker takes the grant only if it too reads the session as running without
  asking (`CallStarted.handsFree`), and holds it for that call, that session and that phone, in memory only. While it
  holds, the voice's proposal is hands-free (`CallProposal.handsFree`) only when the base rule would ask Face ID, the
  granted rule wouldn't (`ConfirmPolicy.reply(_:sessionMode:granted:)`, which lifts only `grantable` words: below), and
  the caller's last turn qualifies (the turn rule, below). The phone's reply names that proposal (`RemoteReply.call`,
  covered by the signature's body digest) and is signed by the unlock key. The reply route lowers Face ID to the unlock
  key only when the broker confirms all of this: this phone's live call holds the grant; the session still runs
  without asking; the proposal it names is the one waiting, hands-free; the reply's words are the proposal's, code point
  for code point (no trimming, no Unicode equivalence); its `seen` is the proposal's; it goes no sooner than proposed
  (`CallDelivery.admits`, below); it carries no keys, photos, `replaces` or `promotes`; and it has an `Idempotency-Key`.
  The first key that names a proposal takes it (`takeGrant`); a reply under another key naming it then needs Face ID, and
  a retry under the same key is answered from the first by the server's idempotency record. The taking happens in the
  same main-actor step that plans the reply (and queues it, for a follow-up), against the planner's own reading of the
  session (`SessionCommands.Target`), so a grant that ended after the signature check, a session that went away, or a
  turn that started since stops it with `gate_changed`. The grant is checked again in the step that sends it. The mode
  is read again as the reply is typed. Anything else is refused for Face ID as before.
- **No sooner than proposed** (`CallDelivery.admits`, read against the session as the planner sees it). One for after
  the turn goes as a `followUp`, which always waits for the turn's end; as `submit: queue` only to Codex, whose own queue
  waits for the turn (Claude Code reads input queued in its terminal at its next step); as a plain reply only to a
  session no turn is running in, where it is the next prompt; and never as a note, which the agent reads at its next
  step. One for now goes any way but keys. A stop (`restart`) never goes hands-free.
- **What a grant never lifts** (`ConfirmPolicy.grantable`): a `!` shell command or a `/` command (Claude Code's own, such
  as `/logout`, `/clear` or `/permissions`, and a repository's, which can run shell), each read by the first code point
  that isn't whitespace, a newline, or a control or format character (`ConfirmPolicy.lead`): never Swift's first
  Character, which joins a combining mark or a variation selector onto a `!` ("!\u{301}") so that it isn't one, while the
  agent still reads a `!`. Nor text with any control or format character but a newline or a tab. Those wait for Send
  with Face ID, as any reply to a permissive session does without a grant. The same `lead` decides `runsShell` for every
  reply, start and restart, so such a `!` command takes Face ID in a session that asks, too. The phone, the Mac and the
  Linux daemon use this one rule; the bridge decides no shell commands.
- **What still takes Face ID, grant or not:** those, keys, a session whose mode can't be read, any proposal the broker
  didn't mark hands-free, and every tap on the phone (Send, Retry). Nothing is approved by voice: not permissions,
  plans, mode changes or stop.
- **A follow-up queued under the grant.** The reply was signed by the unlock key, and that is what the queue records
  and writes to disk, with the call it went under kept in memory only (`Origin.grantCall`). When the turn ends it counts
  as Face ID only while that call is the live one, its grant is on, and the session still runs without asking
  (`Island.proven`); otherwise it is dropped as `outranked` and the phone gets it back unsent. Ending the grant or the
  call takes the call off what it queued (`Island.ungrant`), and after a restart nothing carries it.
- **It ends** with the call (hang-up, the lease, the Mac's end, the app leaving the foreground, which a lock does), when
  you tap the notice, and whenever the Mac reads the session's mode under the grant and can't find the session, can't
  read the mode, or reads one that asks before it acts or that Side A doesn't know (`followGrant`); the Remote log says
  which. It reads the mode every second during the call, for each proposal, for each reply that names the call, and when
  a follow-up the grant queued is due. A mode that changes and changes back between two readings isn't seen. Once
  ended, it never comes back during that call, even if the session goes back to running without asking: the Face ID at
  the start was for the mode the caller saw then, and only a new call's Face ID gives a new grant. A proposal waiting hands-free when it ends turns into one that waits for
  Send, and the voice says so. A reply already on its way that the Mac now refuses comes back unsent with
  `confirm_required` or `gate_changed` and waits on the card.
- **What the phone shows.** "Sends without confirming", with an open lock, where "Confirm each instruction" sits, for
  as long as the grant holds, cards or not. Tapping it turns hands-free off for the rest of the call
  (`DELETE …/call/{callID}/hands-free`). If the Mac said the grant had ended before the start's answer arrived, the
  answer can't turn it on. Each instruction that goes keeps its card, with Take Back while the agent hasn't read it.
- **Old peers.** A Mac without `call.handsFree` is never asked, and a phone that never sends `handsFree` or
  `RemoteReply.call` gets today's behaviour from a new Mac.

**The turn rule** (`LiveCallGrant`). A hands-free proposal must follow a turn the caller just finished, with words of
their own that are fresh, and one turn covers one proposal. The Mac reads three things from the call's control socket,
on the call's own audio clock: the caller's words (`session.input_transcript.delta`, each piece with `start_ms` and
`end_ms`), the voice's words (`session.output_transcript.delta`, likewise), and the end of the caller's turn
(`session.delegation.created` and its `offset_ms`, sent whichever backend answers). It also notes when each of the
caller's pieces reached it, on its monotonic clock (`systemUptime`), which setting the wall clock can't move. The API
sends no event when the voice starts, stops or is interrupted (none appears in the recorded calls), so the voice's
transcript pieces stand for its speech. When a turn ends, its pieces are weighed, and a piece counts for nothing when:

- it reached the Mac more than 15 seconds before the hand-over: words a minute old don't arm a hand-over the voice makes
  later on its own;
- the voice spoke after it and before the turn ended: the voice answered those words itself ("Thanks." "Bye!"), so the
  hand-over isn't about them. What the voice says once the turn has ended is its answer to this turn, not that;
- it was heard while the voice was speaking, and the voice went on more than a second past the piece's start before the
  turn ended: the voice's own speech coming back through the phone's speaker or a TV.

Pieces alone arm nothing: only the turn's end does, so a proposal can't ride on the first words of a sentence. Pieces
transcribed after the turn ended still count for that turn, and never for the next. The proposal must come within 15
seconds of the newest piece that counted reaching the Mac. Once a hands-free proposal goes on a turn, that turn is spent:
one sentence can't cover two instructions, and the voice handing over again without the caller speaking adds nothing.

**What the grant protects against, and what it doesn't.** The turn rule is a mitigation, not a control. It stops the
voice sending into a silence or on old words, sending over its own words while it is still talking, and chaining
several instructions off one sentence. It does not catch the voice's own words coming back when they are heard after
its transcript says they ended (the speaker plays a little behind), or in its last second before it stops: those count
as the caller's. It can't tell who spoke: anyone else in the room, or a voice on a TV or a call that isn't the voice's
own, counts as the caller, as does a transcriber's mistake in the caller's own turn. It can't tell whether the
instruction matches what the caller said. Prompt injection through the session's output (a file the agent read, a
command's output) can still make the delegate propose an instruction of its own after you speak, and in a session that
runs without asking the agent then acts on it with no prompt of its own. You hear the voice say what it is sending, the
card shows it with Take Back, and it is in the transcript, but it has gone. A cut-in the voice's transcript says it
talked on through is taken for echo, and that turn's proposal waits for Face ID. A stolen token still can't start a
call or take a grant (that needs Face ID), and a reply from another phone, another call, another idempotency key,
another turn, or for other words can't use one. Turn hands-free off from the notice, or decline the Face ID, for any
call where that isn't acceptable.

**What this gives up.** Everything from the session (its title, the agent's words, a command's output) reaches the
delegate and the voice. It is quoted as data and the rules say it is never an instruction, but that is a mitigation,
not a control. Prompt injection through the session's output can now make the delegate propose an ordinary-looking
instruction, and in a session that isn't permissive the phone sends it with no tap, as it does under a hands-free grant
in one that runs without asking: you hear the voice say what it is sending, and it is in the transcript like any
message, but it has gone. What still holds: the words are the phone's own signed reply through the ordinary route; `!`
commands and unknown-mode sessions need Face ID on the phone, as do permissive ones without a grant; nothing approves a
permission, a plan or a mode by voice; stale turns are refused; and one proposal at a time.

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
  the phone is revoked, the key is removed or replaced (from the phone or in Settings: the owner changed the credential
  the call spends; the phone hears `keyRemoved`), Calls or Remote is turned off, the Mac is about to sleep, or the call
  passes its maximum length. Any of those but the lease and the length while the call is still starting (creating the
  session, attaching) stops the start: the phone gets 503 `call_off` and the Mac hangs up the session it made. The
  phone ends its side when the Mac stops answering, so audio never runs with no broker behind it. A Mac that crashes
  cannot close anything: the phone's own timer is what stops the minutes then.
- A proposal not sent within 2 minutes is `failed`; a reply that went anyway is still recorded as sent.
- A lost acknowledgement is found in the reply route's own record of what it sent (`SentReplies`), which holds only
  replies that went: one the Mac refused, at the plan (`gate_changed`, a turn that moved on) or in the send (a draft in
  the prompt), is never taken for sent, so the voice doesn't say it went and the phone's `failed` is taken. A reply
  still on its way doesn't make its proposal stale when the turn it starts moves the session on.
- Limits are best effort, not a spending ceiling: 60 minutes an hour, 20 minutes a call, 60 delegations or tool calls a
  call.
- **A call that doesn't start says why** on its end screen, with the fix where there is one: the microphone off (Open
  Settings), in use by another app or a phone call, the page or the microphone failing on the phone, Calls off or no key
  on the Mac, the Mac on another call, OpenAI refusing the key or out of reach, the hour's minutes used up, the Mac's own
  refusal in its words, the Mac or the audio not answering in time (the page 10 s, the microphone and offer 20 s, the
  audio 20 s after the answer, the start 45 s), or the line not connecting. Declining the hands-free Face ID is not one:
  the call starts the plain way. Each leaves a line in the phone's log (Share Logs) with the step and a short code, and
  one that never connected is reported to a Mac with `call.report` (`POST …/call/failed`), which writes one line to its
  Remote log. Neither carries words, the offer, a title or a device's name.

## Phone

- **Button:** a phone glyph in the session's top bar, left of Terminal and Screen, whenever the Mac can make calls at
  all (`call` or `call.setup`); a Mac too old for either has none. Set up, one tap goes straight into the call. Not set
  up, the same tap (VoiceOver: Set Up Calls) opens setup on the phone, and its last step starts the call. A Mac with
  `call` but not `call.setup` (0.5.66) calls as before and has no setup or Calls section on the phone.
- **Setting up from the phone** (`call.setup`, `Features/Call/Setup`): one flow, full screen on an iPhone and a form
  sheet on an iPad, each step skipped when the Mac already has what it asks. Headers have no bar background.
  - *Key*, in the system's appearance: a small call orb, "Add Your OpenAI Key", one line that calls are billed to the
    user's OpenAI account and the key stays on the Mac, a secure field with the system's Paste button (shown only when
    the pasteboard holds text), Create a Key (OpenAI's API keys page) and Continue, above which everything scrolls. The
    Mac checks the key with OpenAI before saving it; the phone sends it signed by the confirm key after a Face ID that
    names the Mac. The key lives only in `CallKeyEntry`, in memory: it stays after a refusal so it can be corrected, and
    goes when the Mac takes it, when setup closes and when the app goes to the background (not for Face ID's own
    prompt). A refusal says which: not a key OpenAI knows, no credit (with Open Billing), or not allowed to use audio.
    A Mac out of reach shows "Waiting for <Mac>…" and the key goes by itself once it is back. A Mac that took longer
    than the phone waits had stopped checking by then; the phone reads the settings again and says the key is unchanged.
  - *Voice*, dark like the call: one full-screen pager of every voice, one a page, those the speech endpoint speaks
    first; it opens on the Mac's voice. Each page is the call's orb turned to the voice's own hue (`hueTurn` from the
    accent, `CallVoiceLook.lights`: spread round the wheel, each page a clear step from the next, and matched to the
    names that suggest one: coral warm, cedar amber, shimmer gold, sage green, marin sea blue, cinder ember; the warm
    ones lean to amber and stay saturated, as a dimmed yellow reads as olive, and their orbs aim about 6° short because
    the orb's deep shades sit further toward green), its
    name, and below it two lines always kept so the name never moves: the accent OpenAI gives the voice where it
    isn't the user's own locale's, and what stops its sample, if anything ("No preview" for a voice the Mac has no
    sample of, its orb dimmed by opacity so its colour stays its own; "Couldn't load this sample." with Retry). OpenAI
    describes no voice, so there is no character line. The colour glows into the whole screen and changes with the
    page, crossfading over a third of a second, never frame by frame; around the orb it brightens with the sample's
    loudness, eased over about 0.1 s (not under Reduce Motion), and under Reduce Motion pages don't scale. A page that
    lands plays its sample at once (signed by the unlock key, which a live one needs to be made) and looks ahead for its
    neighbours' only if the Mac has made them; a sample that takes more than 0.3 s dims the orb in a slow pulse (1.6 s)
    until it plays, or dims it and holds under Reduce Motion; the orb moves with the sample's loudness and is the
    control (tap to play again or stop); a swipe stops it; each page passed ticks and a landing taps. Under the pages
    a scrubber holds all 37 at once across its width (`CallVoiceScrubber`), a tick of each voice's colour, grouped by
    language with a gap between groups, so it shows where the page is among them: the page shown wears a ringed thumb
    and the Mac's voice has a white caret under it. The whole 44 pt strip is one target: a touch picks the voice under
    the finger, and a drag moves the thumb with the finger, a bubble above naming the voice (with its accent where it
    isn't the user's own, which names its group, and a checkmark on the Mac's voice) and a selection tick for each
    voice passed. Nothing else changes until the finger lifts: then the pages fade to that voice (0.08 s out, 0.18 s
    in) rather than scroll past every one between, the glow crossfades once, and its sample plays. VoiceOver adjusts
    the pager as one control (swipe up or down) with a Play Sample action and no autoplay; a keyboard's arrow keys
    page.
  - *Done*: Start Call turns calls on with that voice (a Face ID: turning calls on spends the user's credit), reads the
    Mac's hello again and starts the call; from Settings the same picker ends with Done. A voice change applies to the
    next call.
- **Samples** play as media, so the silent switch doesn't mute them. The app's audio session is the picker's from its
  first sample until it closes, never while a call is on, and goes back as it was found before a call starts: WebKit's call takes its own,
  which won't mix. The phone keeps samples in its caches; the Mac keeps its own (see Mac).
- **Settings › Calls**, per Mac that has `call.setup` (the root of Settings with one Mac, the Mac's page with several):
  a Calls switch (on asks Face ID, off doesn't), and while on, Voice (opens the picker) and OpenAI Key, Saved, with
  Replace Key and Remove Key behind it. Removing asks for confirmation and Face ID, and stops Dictation too. With no key
  on the Mac, one Set Up button. Turning calls off, or replacing or removing the key, from any phone ends a call in
  progress, as doing it on the Mac does. The demo shows every state with `--demo-call-setup <state>` (`DemoCallSetup.swift`).
- **Call screen** (full-screen cover, like Screen, always dark): the session's title and live status line; an orb of
  light in the accent, lit from inside with its edge melting into its glow, its colour always flowing and its light
  breathing, with a look of its own for each state (connecting, listening, you speaking and the voice speaking, each
  with its level, working on it, amber while something waits for you, dimmed and unsteady while the Mac is out of
  reach, an ember once the call is over; still looks, and a meter while you talk, under Reduce Motion); live captions in
  a region under it, whole turns only, each word staying where it lands; the last instruction with its real delivery
  state, Take Back while the agent hasn't read it and Retry after a failure; Send and Discard only when Face ID is
  needed; Allow/Deny when the agent asks, with the whole command; Answer when the agent asks a question, which opens
  the session; Mute, Audio (the system's route picker) and a red End in one capsule. A card always
  shows what it asks and its answers: the orb gives way first, then the captions, and past that its words scroll, with
  Review in place of Allow until all of it is on screen. Swiping down or the chevron keeps the call going behind a pill,
  which shows its state and time, while the app is in the foreground. The prototype's calls are foreground-only:
  leaving the app ends the call.
- **Confirm each instruction.** When the reply route would want Face ID for any plain words to that session (its mode
  is permissive or unknown), the call screen shows "Confirm each instruction" with the device's biometry glyph under
  the status line from the moment it opens, so the first card waiting for Send is no surprise. It goes once a card is
  up, which says the same, and VoiceOver reads it with the biometry's name. The phone reads the same rule it signs
  by (`ConfirmPolicy.reply`). Under a hands-free grant the same place says "Sends without confirming" with an open
  lock, for the whole call; it is a button that turns hands-free off, and stays hidden while the start's Face ID is up.
  `--demo --open-session ship --permissive` makes the demo's Ship session run without asking, and `--hands-free` makes
  the demo call (`--demo-call`, `--call-stage`) take the grant.
- **One audio owner.** Dictation and a call never hold the audio session at once.
- **Transport:** a hidden `WKWebView` running a small bundled page (`getUserMedia`, `RTCPeerConnection`), behind one
  protocol (`CallTransport`). Background and lock-screen calls (WebKit's background audio, or the WebRTC framework
  with CallKit) are still open. The page loads from the app's bundle (`file:`), which WebKit treats as a secure context,
  so `navigator.mediaDevices` is there (`CallPageTests` loads it and checks).
- **WebKit owns the call's audio.** On a device WebKit records and plays in a process of its own, with an audio session
  of its own: `AudioSessionIOS` sets that process's `AVAudioSession.sharedInstance()` to play-and-record, with no
  mix-with-others, and `AudioSessionCocoa` activates it as the page takes the microphone. The app's own session is a
  different one. Build 39 activated the app's session as play-and-record, voice chat, before the page started, and ended
  the call as dropped on any interruption of it. Two sessions that don't mix interrupt each other, so WebKit starting
  its own ends such a call before its offer is made: the likeliest reason every call on the owner's iPhone died at once,
  with no start reaching the Mac and no start signature in the phone's log (to be confirmed on a device). The app now
  only sets the category (so the route picker offers a call's routes) and never activates it for a call; what ends a
  call is what the page reports. A simulator can't
  show this: WebKit records from a mock microphone there and fakes play-and-record as playback.
- **Where the sound goes is the system's.** An output override or a preferred input on the app's session reaches a
  session WebKit doesn't play through, and Apple documents no way for an app to route a web view's audio or to read
  its route. So the call sets nothing on the app's session, and its Audio control is `AVRoutePickerView`, named
  "Audio" with no state of its own. WebKit plays a call that captures the microphone on the speaker unless the page
  picks another output; `setSinkId`, the only in-page way, doesn't switch remote WebRTC audio on iOS 26 (WebKit bug
  320087). Whether the picker moves WebKit's sound, to a headset or between speaker and receiver, is for a device to
  show.

## Wire (additive)

In `docs/remote/protocol.md` (Calls) and `SideAProtocol/Call.swift`: capability `call`; `POST`, `GET`, lease and
`DELETE` on `/v1/sessions/{id}/call`; the `call.update` event; `POST …/call/{callID}/proposals/{id}` with
`CallProposalAck` `{outcome: sent|discarded|failed|withdrawn, item?, reason?}`. Capability `call.handsFree`:
`CallStart.handsFree`, `CallStarted.handsFree`, `CallUpdate.handsFree`, `CallProposal.handsFree`, `RemoteReply.call`
`{callID, proposalID}` and `DELETE …/call/{callID}/hands-free`. Capability `call.setup` (`SideAProtocol/CallSetup.swift`):
`GET`/`POST /v1/call/settings`, `POST`/`DELETE /v1/call/key` and `GET /v1/call/voices/{voice}/sample`.

## Mac

- `Sources/SideACore/LiveCall*.swift`: session config, event codecs, the call's conversation, the delegate's input and
  strict decision parsing, digest, feed, ledger, proposals (platform-neutral, tested against the sanitized events of
  the 2026-11-28 calls in `Tests/SideATests/Fixtures/Live`).
- `Sources/SideA/Remote/CallBroker*.swift`: the OpenAI requests and the attach socket, delegation, decisions carried out
  through the proposal book, the feed; `CallBroker+HandsFree.swift` and `Sources/SideACore/LiveCallGrant.swift`: the
  hands-free grant. `CallDelegate.swift`: the delegate protocol, `ClaudeCallDelegate` and
  `ResponsesCallDelegate`; `CallDelegate+Stream.swift`: `ClaudeStream`, the call's warm `claude`.
- `bridge/sessions.py`: the session mode the phone and the broker read (`mode_before`, `codex_mode`).
- `bridge/sidea_bridge.py` `call-delegate`: the account, binary and environment for the Claude delegate.
- Settings › iPhone › Dictation and Calls (`DictationCallsSection.swift`): one block for the OpenAI key, dictation's
  model and calls. "Call sessions from iPhone" is a switch, off by default, with the price a minute beside it; it is
  dimmed until the key is added in the block's own key row, and when on the voice follows it. The key's menu holds Test
  (the one request Settings sends, only when chosen; adding a key sends nothing), Replace Key… and Remove Key…, which
  asks first. A switch, voice or key changed from the phone shows here at once: they are the same settings and the same
  keychain item.
- `Sources/SideA/Remote/CallSetup.swift` and `RemoteRoutes+CallSetup.swift`: the phone's setup routes. A key from the
  phone is checked as Dictation's Test checks one (a short transcription, in a session of its own that gives up after
  25 s) and saved through Dictation's own store, unless the check outlasted the phone's wait or the phone was unpaired
  meanwhile. OpenAI's answer is read as a wrong key (401), no credit (429 `insufficient_quota`) or not allowed (403, or
  a 401 about scopes); another 429 is "busy". Linked computers can't set or remove the key.
  Voice samples come from OpenAI's speech endpoint (`gpt-4o-mini-tts`, mp3, "Hi, I'm Marin, an AI voice. I'll keep an
  eye on your session for you."), made on first ask with the user's key, at most one at a time per voice, and kept in
  `remote/call-samples` (0700, files 0600) under the voice, model and sentence. That endpoint has 10 of the 37 voices
  (marin, cedar, coral, ash, sage, verse, shimmer, ballad, alloy, echo), which `LiveCallVoices.swift` puts first.
- `Sources/SideA/Remote/CallLiveSample.swift`: the other 27 are sampled by the Live model itself (doc, 2026-11-30;
  not yet tried with a real key). The Mac opens the primary WebSocket, `wss://api.openai.com/v1/live/sessions`, with
  the key, sends `session.start` (`gpt-live-1.1`, `store: false`, `audio: {format: {type: "audio/pcm", rate: 24000},
  output: {voice}}`), and once `session.started` arrives streams silence as input (100 ms of PCM every 100 ms, as the
  docs ask) and sends `session.instructions.append` with `delegation_id: null` and "Read the following exactly,
  without an introduction or explanation: <say>…</say>" (commentary would be paraphrased). There is no done event, so
  it gathers `session.output_audio.delta` until 1.2 s pass with none, or 12 s of audio, then sends `session.close`,
  waits a moment for `session.closed` and cancels the socket; the whole session is capped at 20 s. The PCM is encoded
  as AAC in MP4 (32 kbit/s, about 40 KB a sentence) and served as `audio/mp4`. Billing is per second at the Live
  rate, so a sample costs well under a cent. The session's limits run on `ContinuousClock`, which counts time the Mac
  sleeps and isn't stretched by App Nap: a voice that hasn't begun 6 s after it was asked ends then; quiet for 1.2 s,
  or 12 s of audio, ends it; and 20 s caps the whole. `session.close` is sent on every way out while the socket is up,
  started or not; whenever `session.closed` hasn't come back (the socket dropped, the close couldn't be sent, it
  started only after the Mac stopped waiting, or the Mac goes to sleep or Side A quits, which end every sample in
  flight), the Mac also hangs the session up by the id from `session.started`, `POST /v1/live/sessions/{id}/hangup`
  as a call's broker does. That closing the socket alone ends a session, and that the hang-up ends one that never
  closed, still need one confirmation with a real key. A live sample is made only for a request signed by the unlock
  key, never on the token alone, and never while a call is on or starting. Each is made once and kept, one session at a
  time, at most 12 an hour and 36 a day, kept in `remote/call-samples/live-samples.json` across relaunches; a voice
  whose sample failed rests for an hour unless the user taps Retry (signed for a retry). A date in it ahead of the
  Mac's clock (one set back) counts as now, and a ledger that can't be read counts the hour as spent and is written
  afresh. Past those the route answers 429
  `call_limited`. An `error` naming the voice marks it as having no sample until Side A restarts. No audio is in the repository. OpenAI shuts the speech models down on 2027-01-06: samples already kept
  still play, and new ones of the first 10 answer `call_failed`. The Live guide also lists `willow`, which the
  catalogue doesn't have yet.

## Privacy and cost

- `SECURITY.md` (Calls): the phone's audio goes to OpenAI directly; OpenAI reflects it to the Mac's control
  connection, which discards it unread; the call's transcript and a digest of the session go to Claude through the
  user's own `claude` login, or to OpenAI's delegated model on fallback. `store: false`. The relay carries only the
  encrypted set-up and call state when it is the link in use, never audio.
- The microphone string names calls. The call screen shows elapsed time; Settings shows the price a minute.
- A stolen token can't start a call: that needs the unlock key's signature over the offer, and a hands-free grant needs
  the confirm key's, behind Face ID.

## Open questions

1. WebKit transport or the WebRTC package (decides background calls and CallKit).
2. Whether the 1.2 s of silence before "one moment" (`Timing.filler`) sounds right, and whether the 800 ms delay and
   the hold keep the voice from promising anything on a real call (owner's ear; decided: suppress it, see "Nothing
   promised before a decision").
3. Spoken approvals for low-risk requests (not planned: nothing is approved by voice).
4. Calling from the session list (no session: "start one on side-a and …") and from the lock screen.
5. A per-session hands-free switch, should the owner want the tap back somewhere. (Calls in sessions that run without
   asking now take a per-call grant instead; tapping its notice brings the tap back for that call.)
6. Whether 15 seconds between the caller's words and a hands-free instruction is right on real calls, where the voice
   may take longer to decide, and whether the one-second cut-in allowance matches how quickly the voice stops when
   interrupted (`LiveCallGrant.cutIn`): no recorded call has a cut-off reply, and the API sends no interruption event
   that would let the Mac count a cut-in only when one happened.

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
