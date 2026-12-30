# Security and privacy

A login lives on one computer at a time, and Side A never copies one to a service. It writes logins in three cases: a move to another of your computers that takes the session's login with it (below), a renewal, when a Claude login's
short-lived access token has expired, and a trade, when Autopilot moves running sessions off an
account near its limit. A trade the account doesn't need yet waits until its sessions have been
quiet for five minutes, because the move costs them their prompt cache.

- **How a trade stays safe.** Two Claude logins swap Keychain items: the full account's login
  goes to the item of an account no session is using, and that account's login goes to the item
  your sessions read, which they pick up within about 30 seconds. Both logins' Claude Code refresh
  locks are held and both owners are verified first. A journal of the trade (the Keychain item
  "Side A swap journal") is saved before any write; if a write fails or Side A stops midway, the
  next run finishes the trade from it, always forward. Each refresh token stays in exactly one item, so none is ever spent twice. MCP logins stay
  with their item. A Fable-share trade swaps two logins that both have running sessions, under the
  same locks and checks. Because a half-finished trade there would leave both sessions on one login,
  Side A first rewrites both items as they are (a Keychain that refuses writes stops the trade
  before anything moves), retries for about 20 seconds, and if the trade still can't finish, puts
  both logins back and drops the journal. If even that fails, Side A leaves both refresh locks in
  place, so neither session refreshes the shared login until the locks go stale a minute later,
  and finishes the trade from the journal on its next run.

- **`~/.claude/.credentials.json`.** Where this file exists, a running Claude Code session on a Mac reads its login again
  only when the file's date changes. Whenever a login changes, Side A sets the date to now, here and in the account's own
  profile folder. It never reads, writes or creates the file.
- **When a session undoes a trade.** A session that kept the login a trade moved away can renew
  it and save it back into its item, over the login the trade moved in. That account then has no
  login and would ask you to sign in. For an hour after each trade, Side A keeps the two logins it
  moved in a Keychain item named "Side A trade watch …", used only for this, and follows them as
  they renew. If one account turns up in both items, and the copy the session saved is newer than
  the one the trade left, Side A puts the overwritten login back into the item it came from,
  undoing the trade, and tells you. It never replaces a copy that was renewed since the trade,
  and waits while a session runs on that item or a sign-in writes it. The copy is deleted at
  Side A's first check after the hour, or by the next trade of either item.

- **When a login is overwritten.** A `/login` typed in a session, or a session saving an old
  login back, replaces whatever its Keychain item held. On every check and before every sign-in
  Side A looks up who owns each item and points each account at the item holding its login, so
  no two accounts share one and an account with none gets an empty item to sign in to. It keeps
  each account's newest login in a Keychain item named "Side A login backup …", never used to
  sign in and never renewed, and puts it back only when no item (nor a trade's saved copy) holds
  that login any more, so it is never a second live copy. A signed-out account is left signed
  out; signing out, removing an account and uninstalling delete its backup. A spare copy of a
  login another item holds, which no running session reads, is deleted, since the first refresh
  of either copy would end the other.

- **Pool mode (off until you turn it on).** When a second account of one agent arrives, Side A asks
  whether sessions should carry on with it once the first is full, and until you answer it moves
  nothing and changes no file of yours. On, Side A listens on `127.0.0.1` only, and accepts a request
  only with the random 256-bit key it keeps in `runtime/pool-key` (readable only by you), which the
  shell line passes as `ANTHROPIC_AUTH_TOKEN` only to `claude` commands (the Anthropic SDKs read
  the same variables, so other commands never get it), and never over a base URL or token you set
  yourself. It answers only Claude Code (by its user agent) and forwards only `/v1/` routes, to
  `api.anthropic.com` and nowhere else, with the access token of the account it picked, read from
  that account's item through the bridge and renewed there under Claude Code's lock; tokens stay
  in memory and are never written elsewhere or logged. Claude Code's prompt-cache breakpoints are
  sent hour-long, as Claude Code itself sends them for a subscriber.

- **Sharing the pool with your other Macs (off by default).** Side A then also listens on this
  Mac's Tailscale address only, behind a second random key (`runtime/pool-share-key`, replaced
  with New Key), and serves a connection only when `tailscale whois` says the peer is signed in to
  Tailscale as the same user as this Mac, so a shared node or someone else on the tailnet is
  refused. That check runs when a connection opens, before anything is read, and its answer is kept
  for a minute at most. A caller without the key can send 64 KiB; every request has two minutes to
  arrive. A Mac signed in with a tag has no user to compare (every tagged node shares one identity),
  so sharing is refused there. Tailscale encrypts the traffic. The pool never sends a login; another Mac that ran
  `sidea pool join` keeps only the URL and key, in a file readable only by you. Anthropic does not support routing a subscription
  through a proxy, and the setting says so.

- **How renewal stays safe.** It takes Claude Code's own refresh lock for that login, re-reads
  the stored login inside the lock (if a session renewed it first, that one is used), sends the
  same request to the same endpoint with Claude Code's client id, and saves the result the way
  Claude Code does. Only the Claude login is replaced; MCP logins in the same item are kept. A
  refresh token is never spent twice. Side A holds off being stopped from the request until the
  answer is saved; if the Keychain refuses the save, the renewed login waits in the login backup
  and the next renewal spends it. On `invalid_grant`, Side A re-reads the item and retries once
  with a strictly newer copy of the same account's login that it holds: another item with a
  confirmed owner and no running session, the backup, or a trade's saved copy. An older copy is
  never sent. `autopilot.log` gets each outcome's HTTP status, OAuth error code, slot, age and
  whether a session was running, never a token or the response's other words.
- **Live limits.** Side A wraps the Claude Code statusline command. The wrapper saves the
  statusline input (limits, model, working folder, context and cost) to `~/Library/Application Support/SideA/runtime/live`,
  one file per account and one per session,
  readable only by you, then runs your own command with the same input. No login passes through it.

- **Logins stay in their CLI's Keychain items.** Claude logins live in Claude Code's default
  item and Side A's profile items; a trade can move one to another of these items. A login that is going to
  another of your computers with a session waits in an item of Side A's own until that computer has it, and stays here
  if the Keychain won't take it out of its item. Codex logins stay in
  `~/.codex` or the account's profile.
- **What it reads:** each account's access token, to call the usage and profile endpoints
  the CLIs use, and the Codex id_token, to name the account. Every read checks that the
  token belongs to that account and refuses one it cannot verify. The Setup tab reads
  `~/.claude.json`, `.mcp.json` in folders you ran sessions in, `~/.codex/config.toml`, hook
  settings, skills and agents, read-only; MCP env and header values are dropped in the bridge
  (only their names are shown), as are arguments: URLs leave as `scheme://host[:port]`, and server,
  hook and statusLine commands as the program's name (plus the script an interpreter runs). **Check connections**
  runs `claude mcp list` from your home folder, which starts each configured server once.
- **What it writes:** its own folder in `~/Library/Application Support/SideA`, plus these
  changes to files you own (the live-limits statusline is on by default; the rest are opt-in).
  Each is marked, sits beside your own entries, can be turned
  off in Settings, and is removed cleanly by turning it off or by **Remove Side A**:

  | Setting | File | Change |
  | --- | --- | --- |
  | Switch in Terminal | `~/.zshrc` | One line marked `# side-a shell integration`. **Carry On**, Pool mode, **Use** and **Open Terminal** need it and say so before they add it |
  | Keep Terminal sessions running when their window closes | `~/.zshrc` | A second line marked `# side-a host terminal sessions`: `claude` and `codex` functions that start interactive runs in Side A's tmux server |
  | Live limits from Claude Code | `~/.claude/settings.json` | `statusLine` wrapped; your own command is kept and restored exactly |
  | React the moment a limit hits | `~/.claude/settings.json` | A `StopFailure` hook marked `side-a-limit` |
  | Answer Claude Code in Side A | `~/.claude/settings.json` | `PermissionRequest`, `Stop`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure` and `PostModelSwitch` hooks marked `side-a-island` |
  | Answer Codex in Side A | `~/.codex/hooks.json` (or `$CODEX_HOME`) | `PermissionRequest` and `Stop` hooks marked `side-a-island` |
  | Mad Max | none beyond the two rows above | Settings in `mad-max.json` and, while it is on, the file `runtime/mad-max`, both in Side A's folder and readable only by you. See [Mad Max](#mad-max) |

  Side A 0.5.76 and earlier could also add one tile for `Side A.app` to the Dock's list (`com.apple.dock`, `persistent-apps`),
  when that was chosen in the first run. **Remove Side A** takes it out and restarts the Dock.

  The three **Answer … in Side A** switches are off until you turn one on (**Connect** on a session that is waiting, or
  **Configure…** beside the agent in Settings > Providers), turn on Notch or pair an iPhone; the last two add Claude
  Code's hooks only. Turning the notch off or removing your last iPhone leaves the hooks, since the Sessions window
  answers through them too; their own switch takes them out. When Side A isn't running they exit at once and the CLI asks
  in the terminal. A request that its agent shows nowhere else (Codex, Antigravity, an automated run, a Claude subagent) goes back at
  once when the notch, banners and iPhone are off and the Sessions window is closed.

- **A project's account.** Choosing an account for a project stores the path of its git folder and
  the account's id in `config.json`, and nothing in the repository. If Switch in Terminal is off, Side A
  asks before it adds that line; without it, only sessions Side A starts follow the choice. While it is on,
  `runtime/project-accounts` lists those paths with the login each uses, and the `~/.zshrc` line,
  only while that file exists, looks for the folder's `.git` before each command: it reads the
  first line of a `.git` file and of the `commondir` it names, and runs no program. A project whose
  account is signed out points at an empty folder in `runtime/signed-out/`, so `claude` there has
  no login instead of another account's. If you sign in at the prompt it then shows, that login is
  saved for this folder alone: Side A doesn't list it, and **Remove Side A** doesn't delete it. Sign
  in from Side A instead. Turning Switch in Terminal off removes the file.
- **Claude Code's account question.** When a session's login changes, Claude Code (2.1.339 and
  later) asks which account should go on with it, because going on sends the conversation so far
  under the new account, where that account's organisation may be able to read it. While Autopilot
  and **Continue sessions once a limit lifts** are both on, Side A answers for you, so a session it moves
  carries on. It does so in two ways. The `~/.zshrc` line above, and the launch file of a hosted
  session, start `claude` with `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1`: only while Side A runs, new
  commands use an account Autopilot may use and has another to move them to, the terminal isn't
  pinned (`sidea use`) and has no API endpoint of its own, the command isn't `claude --continue` or `--resume`, and never over a value
  you set.
  `runtime/continue-accounts` holds the app's process id while this applies and is removed when it
  doesn't; a session keeps the value it started with until it ends. And in a session already
  showing the question, in Side A's tmux or yours, Side A presses the keys that continue once,
  only for an account in your library; this needs only **Continue sessions once a limit lifts**. It never
  picks "don't ask again", and in the usage-limit menu it only picks "Stop and wait", never usage
  credits. Turn **Continue sessions once a limit lifts** off to be asked every time, in sessions you start after that.
  **An employer's login:** taking it out of Autopilot stops Side A moving its sessions. It doesn't stop
  `/resume` inside a session on another account from opening its conversations unasked; only turning the
  setting off does.
- **Hosted sessions.** Sessions Side A resumes or forks run in its own tmux server (`tmux -L
  sidea`, socket `/private/tmp/tmux-<uid>/sidea`, config `runtime/tmux.conf`; your own tmux and
  `~/.tmux.conf` are untouched) and the terminal tab attaches to them. The tmux is the build
  signed with the app at `Contents/Helpers/tmux`; development builds fall back to Homebrew's
  tmux 3.4 or later. The server starts with a fixed environment, so variables of the tab that
  started it never reach other sessions. A session you start in Side A runs there too. Side A starts that server
  (holding no sessions) when it launches, so the first session doesn't wait for it. None of this changes `~/.zshrc`; only the switch above does.
  What you have typed to a session in the Sessions window and not sent is kept in
  `runtime/session-drafts.json` (readable only by you) so it survives a quit; a draft goes from
  the file when it is sent or cleared, and one older than 30 days is not brought back. Comments on a session's changes that
  you haven't added to a message are kept the same way in `runtime/session-comments.json`. A message set aside with ⌘S is kept in
  `runtime/prompt-stash.json` (readable only by you) until it is taken back or removed. Side A reads
  `side-a.json` and `package.json` in a session's folder for the commands under Run, and runs one
  only when you choose it, in a terminal tab, after showing you a command it hasn't run in that
  folder before. Changes runs the system `git` in the session's folder to read diffs and the
  commit list; it changes nothing there, and it runs with the repository's external diff tools,
  text converters and file-system monitor turned off. A clean filter the repository configures
  can still run, as it does for any `git diff` there. Edit from
  Here writes one new file beside a Claude conversation in `~/.claude/projects`: a copy of it that
  ends before the chosen message, under a new id and readable only by you. The conversation it
  copies is not changed. Each session's launch file and first prompt live in
  `runtime/hosted/<name>/` (0700; the prompt is deleted as the session reads it, the last screen
  is kept as `last.txt` for 7 days). Text typed into a session goes through tmux's stdin, never
  its command line, with control characters removed. Side A presses Enter again only while the
  prompt still holds exactly the text it pasted, and never types over a draft. A session started
  with a worktree gets `<repo>/.sidea-worktrees/<name>` on a new local branch `sidea/<name>`
  (no upstream), one `/.sidea-worktrees/` line in the repository's `.git/info/exclude`, and copies
  of the checkout's gitignored `.env*` files that its commit ignores too (listed in `runtime/hosted/<name>/copied.txt`). When
  the session ends, copies still identical to their source are deleted, then the worktree and
  branch are removed only if git and Cleanup's checks allow it; nothing is forced. Hosted Codex
  sessions start with `check_for_update_on_startup=false`, so no update prompt waits unseen.
- **Clean up (on request only).** Archiving moves conversations older than the chosen age from
  `~/.claude/projects` and `~/.codex/sessions` into `archive/` in Side A's folder, keeping their
  relative paths; nothing is deleted, pinned and running sessions stay, and **Restore archived** moves
  them back. Removing a worktree runs `git worktree remove` without `--force`, so git refuses one
  with changes or untracked files. Side A also refuses, checked again at removal, one any process
  has as its working folder, one whose HEAD is on no branch, tag or remote, and one with ignored
  files other than build output (`node_modules`, `.build`, `dist` and the like). Listing worktrees
  runs read-only git commands in the repositories your sessions ran in, and `lsof` for working folders. Git's `core.fsmonitor`, a
  program the repository can name, is off for these and wherever Side A makes worktrees or lists files or changes.
- **Quitting sessions and servers (on request only).** Quit Session and Quit Idle send the
  session's process a quit signal (SIGTERM), which also stops what it started, as Continue in Side A
  does before resuming the session in Side A's terminal; Stop Server
  signals only the process listening on that port. Each asks first. Right before signalling, Side A
  lists again and checks it is the same process (pid and start time), that a session is still idle
  and a server still belongs to that session; it never signals pid 0, launchd or itself. Memory and
  ports come from the kernel's process list, `ps` and `lsof`, read-only. Running Codex sessions are found the same way (one
  `lsof` names each one's open rollout), and `tmux -L sidea list-panes` says which run under Side A's
  own tmux server.
- **The bridge's compiled form.** Python would compile Side A's scripts on every start, so their compiled form is kept in
  `runtime/compiled` (readable only by you) and made again when a script changes. Nothing is written inside the app.
- **Images stay in the transcripts.** The session index records where each image's base64 sits in
  a transcript (offset, length, SHA-1, size), never the bytes, and the bridge never prints them. An
  image Codex keeps in its own file is read only if it starts with an image signature. A small copy of an image a phone
  asked for is kept in `runtime/thumbs/` (mode 0700, files 0600); during indexing, at most once an hour, Side A drops
  copies whose transcript image is gone and removes the oldest past a 200 MB cap.
- **Tokens are never logged, printed or uploaded.** The identity cache stores a hash prefix of
  each token, never the token. Side A saves a renewed login to the Keychain through `security`'s
  standard input, so it stays out of process lists. A login too long for that goes to `security`
  as a command-line argument, which is what Claude Code itself does, and for that moment it is
  visible to other processes running as you.
- **Claude Code and Codex hooks.** They run a small stdlib script with Python in isolated mode (`-I -S`), so nothing
  from the session's folder is imported. It talks to Side A over a Unix socket at
  `~/Library/Application Support/SideA/runtime/island.sock` (mode 0600); Side A accepts a
  connection only from a process of the same macOS user (peer uid check). The hook sends the
  request (tool, command or diff, folder, session id) and gets back allow, deny, an "always"
  rule, or "ask in the terminal". If Side A is closed or anything fails, the hook exits quietly
  and the CLI asks in the terminal as usual. No login passes through it.
- **Destructive requests need a click.** Commands such as `rm -rf`, force pushes, `git reset
  --hard`, disk writes, database drops, reads or edits of credentials, and writes to what runs by
  itself later (shell startup files, launch agents, git hooks, agent settings) are flagged. So is a command that leaves
  Claude Code's sandbox, a search whose `glob` names secrets, and the same command in another tool (Monitor, PowerShell, an
  MCP server's shell). Paths and program names count in any letters, as a Mac's disk reads them. Neither
  a shortcut nor Always approves them. Always adds the rule Claude Code itself suggests; Codex never
  receives rules. This guard is advisory: it reads commands word by word as a shell would, but a
  program can do anything once it runs, so it catches mistakes and obvious tricks and is no sandbox.
  A command it can't read rates higher, never lower. Bidi, zero-width and control characters are
  shown as `⟦U+202E⟧` and rate at least Unlock, as do many blank lines or spaces; what runs is unchanged.
- **The card says what the call holds.** Whatever a tool's input asks for beyond its command, file or address gets a line
  of its own: every match in the file, a deleted notebook cell, running in the background, the commands a plan lets
  through. The agent's own description is shown as its words, never in place of the command. The menu, the board and a
  notification offer Allow only when all of a request shows there.
- **Notes and stops.** Sending a note or a stop to a working session writes
  `runtime/mail/<pid>.json` (folder mode 0700). The `PreToolUse`, `PostToolUse` and `PostToolUseFailure` hooks check for
  that file with one shell test per tool call and start Python only when it exists. A note is
  added to the session's context after its next tool call; a stop ends the turn before the next
  tool runs. Mail for sessions that ended is deleted.
- **Reply** wakes a finished Claude Code session through its `Stop` hook (`asyncRewake`): the
  hook waits in the background for up to an hour and hands your text to Claude Code as the
  session's next instruction. Nothing is typed into your terminal.
- **Opening terminal tabs.** Go and Show in Terminal use Apple Events to bring forward the tab in
  Terminal, iTerm or Ghostty (macOS asks once). For Warp, Side A reads Warp's own session
  database read-only and, with Accessibility permission you grant, raises the window and picks
  the tab with Warp's ⌘1–9 shortcuts. A new tab's command is typed into Ghostty and iTerm, so a control character in a
  folder's name is typed as `\003`, never as itself. `sidea` and `sidead` print such a character in a name as `⟦U+0003⟧`.
- **Starting a 5-hour window** runs the CLI with one short Haiku message; the CLI refreshes
  its own login if it needs to.
- **Network.** Side A calls the Anthropic and OpenAI endpoints the CLIs use (usage, profile,
  login renewal), the signed update feed, and every five minutes the public
  `status.claude.com/api/v2/summary.json`, to tell you when an incident affects Claude Code or
  the API, and once a day LiteLLM's public price list on GitHub
  (`raw.githubusercontent.com/BerriAI/litellm/…/model_prices_and_context_window.json`) for
  "Worth at API prices". Neither request carries account data. A session with a pull request on github.com has your own `gh` read
  its state: at most once a minute while a Mac view or a connected phone is watching, every ten minutes otherwise or while
  closed, and no longer once merged with no pending checks. Adding an agent from the ACP Registry reads its public list
  (`cdn.agentclientprotocol.com`), and Side A Remote uses Side A's relay (`push.getsidea.com`, below). With Remote's Dictation or calls set up, it also calls
  OpenAI with your key, at the endpoints listed under Side A Remote (Dictation, calls, and setting calls up from the
  phone), among them `api.openai.com/v1/audio/speech` and `wss://api.openai.com/v1/live/sessions` for voice samples.
- **Sync with your other Macs** also writes `preferences/<machine id>.json` to the Side A folder in your iCloud Drive: island,
  keep-awake, sound, banner, player and resume-terminal settings, with when each was set and the hashed id of the Mac that set
  it. Logins, Remote settings, pairing, lid-closed keep-awake and session names never go there. Files from other Macs are
  treated as untrusted: a broken one is skipped, and a value is applied only for a listed setting of the right type and range.
  An arriving "Notch on" installs the Claude Code hooks, as its toggle would; nothing that arrives removes them. Lid-closed keep-awake and Remote always
  need approval on each Mac.
- **Analytics** are off unless you opt in, and never include account data.
- **Updates** are Ed25519-signed (Sparkle), and installers are Developer ID signed and
  Apple notarized. Side A polls `https://getsidea.com/appcast.xml` conditionally (`If-None-Match`), verifies the
  embedded Ed25519 appcast signature via CryptoKit against `SUPublicEDKey` before parsing, and stages signed binary
  deltas (`.delta`) or universal `.tar.xz` archives into `~/Library/Application Support/SideA/updates/cache/` (mode 0700)
  after verifying each artifact's Ed25519 signature and exact length. At install time, an ephemeral loopback server on
  `127.0.0.1` (port 0, authenticated by a random 256-bit URL path token so no secret header can ever be sent to remote
  hosts) feeds the verbatim signed appcast and verified cached bytes to Sparkle without re-downloading. If Sparkle's XPC installer fails twice or a new
  build crashes repeatedly before passing its 10-second startup health check (`updates/health-sentinel.json`), the
  isolated Developer-ID-signed helper `Contents/Helpers/SideARecovery` (identifier `com.sidea.recovery`, hardened
  runtime, independent Ed25519 + `SecStaticCodeCheckValidity` verification for Team `NV46KL65S9`) atomically applies the
  verified update or rolls back to the APFS clone saved in `updates/lkg/Side A.app`.


## Providers and Antigravity

Side A stores provider configuration in `<root>/providers.json` (0600). Environment variables marked for Keychain
store only an `<instanceId>:<varName>` reference in that file. The secret lives in the local Keychain under the
`Side A provider secret` service. Side A passes resolved secrets in the configured ACP process environment.
Remove Side A deletes that service’s items.

Opening the ACP Registry tab requests the catalog from `cdn.agentclientprotocol.com`. Adding an entry saves its
launch configuration. Testing it starts the selected executable, which can include an `npx` or `uvx` package runner.
The ACP test opens a stdio connection and closes it after the handshake.

The **Answer Antigravity in Side A** switch is opt-in. The bridge manages the `side-a-island` key in
`~/.gemini/config/hooks.json`. Turning the switch off or removing Side A removes that key. To find
the login `agy` uses, Side A runs `agy login --status` and keeps the email it answers in `runtime/antigravity-login.json`
(0600). It asks again when the date of `agy`'s Keychain item changes, and reads that date only, never the login. For an `agy`
before 1.5.28 it reads `~/.gemini/antigravity-cli/user_email`.

## Mad Max

**Mad Max** (Settings > Notch, off by default, confirmed when turned on) answers every permission request that reaches Side A with
a plain allow, without showing it. It never saves an "always" rule and never changes a session's permission mode. Questions and
plans stay yours. It can only be turned on from the Mac's own Settings: it is not one of the settings your Macs share, and a
paired phone has no way to turn it on. It is off again whenever Side A starts. Its file, `mad-max.json`, keeps your guards and
lines but not whether it is on, so no program can turn it on by writing that file. A program that can write your files could still
loosen the guards there for the next time you turn it on; a request to change that file is marked as destructive.

Guards stop bulk deletes, rewriting git history or discarding work, disks, sudo and shutdown, credentials files, agent settings
(Side A's own included) and things that run later, leaving Claude Code's sandbox, and commands Side A can't read, such as
`eval "$X"` or `curl … | sh`. Each can be turned off, and you can add lines of your own. A guarded call is denied, or, in Claude Code, shown to you if you choose Ask me;
Codex and Antigravity can't be made to wait for you, so theirs are always denied. Because a session
that skips permissions may raise no request, the `PreToolUse` hooks also ask Side A before each tool call while Mad Max is on.

**A guard is a seat belt, not a sandbox.** It reads the text of a call. It does not see what a script, a Makefile or a program does
once it runs, so an agent that writes a script and then runs it gets past it, and so can a command written to deceive. Not guarded unless
you add a line for them: deleting files by name or by a pattern such as `*.log`, also one by one in a loop; emptying or overwriting
a file; moving a branch back with `git reset HEAD~3`; printing the environment with `env`; databases (`DROP TABLE`,
`prisma migrate reset`); containers and their volumes; and publishing, deploying or destroying something remote (`terraform destroy`,
`gh repo delete`).

**Guards need Side A.** If Side A is closed, nothing is accepted for you and nothing is guarded either: the CLI goes on as it is set
up, so a session that skips permissions runs the call. The same goes for a check Side A doesn't answer within two seconds; a request
the CLI raises waits longer, and is still judged by the guards before it is accepted. Quitting Side A removes
`runtime/mad-max`; after a crash the first hook to find nobody listening removes it. The last 50 accepted and blocked calls are
kept in memory only, with secrets taken out, for Show Recent.

## Keep awake

**Keep awake while agents work** (Settings > General, off by default) needs no privileges. While
a Claude Code session is busy in its registry (`~/.claude/sessions`, read-only), or its status is
`shell` (the turn ended but a background Bash job still runs), or a Codex rollout in the last 14
dated folders of `~/.codex/sessions` (read by modification time only) was written in the last 90
seconds, Side A holds one `PreventUserIdleSystemSleep` power assertion named like "Side A: 3
agents working" (`pmset -g assertions` lists it), and releases it two minutes after the last one
stops, or when you quit. With the switch on, a paired phone holds it too, until half an hour after it was last connected: a
sleeping Mac can't be reached. A busy session counts as stuck, not working, once neither its transcript
nor its subagents' transcripts have changed for three hours. While one is busy, Side A also reads the
session list the Sessions window shows (from its session bridge, which lists the running processes and reads the end of
each transcript, read-only), and a session that list shows stopped with Control-Z, or done with its
turn, doesn't count.

**Also with the lid closed** needs root, because macOS sleeps a closed MacBook regardless of
assertions. Side A asks for no password and writes nothing to `/etc` or `/Library`. It registers
a small helper that ships inside the signed app through Apple's `SMAppService.daemon`, and you
approve it once in System Settings > General > Login Items, where it stays listed under Side A
and can be switched off at any time. Its launchd job,
`Side A.app/Contents/Library/LaunchDaemons/com.sidea.keepawake.plist`, is exactly:

```xml
<key>Label</key>                       <string>com.sidea.keepawake</string>
<key>BundleProgram</key>               <string>Contents/MacOS/SideAKeepAwake</string>
<key>MachServices</key>                <dict><key>com.sidea.keepawake</key><true/></dict>
<key>AssociatedBundleIdentifiers</key> <array><string>com.arnenoori.sidea</string></array>
<key>RunAtLoad</key>                   <true/>
<key>KeepAlive</key>                   <dict><key>PathState</key><dict><key>/private/var/db/com.sidea.keepawake</key><true/></dict></dict>
```

The helper (`SideAKeepAwake`, identifier `com.sidea.keepawake`, signed with Side A's Developer ID
team and the hardened runtime) runs as root and answers one XPC call, `setLidSleepDisabled(Bool)`.
Through `NSXPCListener.setConnectionCodeSigningRequirement` it accepts only callers that satisfy
`anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "<its own team>" and (identifier
"com.arnenoori.sidea" or identifier "com.arnenoori.sidea.dev")`. An ad-hoc or unsigned build has
no team, so its helper accepts no one. Side A, in turn, only talks to a helper with that
identifier from its own team. The helper runs nothing but `/usr/bin/pmset -g`, to read the
current setting, and `/usr/bin/pmset -a disablesleep 1` or `0`.

It never leaves sleep off without a running Side A asking for it:

- It turns sleep off only while a connected Side A asks, and gives it back when Side A asks,
  quits or turns the option off.
- If Side A's connection drops without giving sleep back (a crash, a force quit, or an update's
  relaunch), the helper waits 30 seconds for a new Side A to ask, then restores sleep.
- Before it turns sleep off, it records that the setting is its own in
  `/private/var/db/com.sidea.keepawake` (an empty root-owned file), and removes the file once sleep
  is back. When it starts (at every boot, through `RunAtLoad`) and finds that file, it restores
  sleep first. On `SIGTERM` (unregistering, shutdown) it restores sleep before it exits.
- If you turned sleep off yourself (`pmset -a disablesleep 1`), it leaves your setting alone.
- With nothing to do, it exits after 10 seconds; launchd starts it again when Side A asks. While
  that file exists, launchd keeps it running, so a helper that crashes while it owns sleep comes
  straight back and restores it.

Side A asks only while agents work (and for the same two-minute grace), or, on power only, for the phone's half hour. Agents
count on battery too if **Also on battery** is on, and never below 20%. When sleep comes back while the lid is closed and
no external display is in use, Side A also releases its assertion and, if the lid is still closed
30 seconds later, runs `/usr/bin/pmset sleepnow` (no privileges needed), so a closed MacBook in a
bag doesn't stay awake until it is opened again.

Turning **Also with the lid closed** off, or **Remove Side A**, gives sleep back and unregisters
the helper (`SMAppService.unregister`). Deleting the app removes it too, and so does switching it
off in Login Items. The demo (`--demo`) holds no assertion, registers nothing and runs no `pmset`.

## Side A Remote

**Remote** (Settings > iPhone, off by default) lets paired iPhones see sessions, answer requests,
reply and watch hosted sessions. Turning it on makes Side A listen on one port (47800; 47900 for
development builds) on the Mac's Tailscale address, plus the Wi-Fi address if you turn on Wi-Fi
(off by default, since Tailscale and the tunnel already reach the Mac), and opens the relay tunnel
below. A plain socket on that address hands each connection to a TLS 1.3 listener bound
to `127.0.0.1`; REST and WebSockets share it. The TLS key is a self-signed P-256 identity in your
Keychain. The pairing QR code carries the SHA-256 of its public key, and the phone refuses any
connection that presents another key, so nothing else on the network can stand in for the Mac.

- **Pairing** needs the pairing sheet open. It shows a one-time code (five minutes, single
  use, renewed at most six times while the sheet stays open). Both the phone and the Mac then
  show a six-digit comparison code computed from that code, both sides' nonces and keys, and
  the TLS key the phone saw. You approve that exact attempt on the Mac. If a second device uses
  the same code, both attempts are voided. A code must name the Mac's id, and the phone stops if the Mac that answers has
  another id, so a link can't quietly take over a paired Mac's token, keys and pin. A code with a different key from a paired
  Mac's, or a paired Mac's name on a different id, gets a warning and Pair Anyway. Agent text and terminals can't open pairing
  links, in either form. App Review's demo link asks first when a Mac is paired, since it disconnects them.
- **The relay tunnel** (Reach this Mac from anywhere, on by default while Remote is on; turn it off
  in Settings > iPhone) keeps a connection open from the Mac to `push.getsidea.com`, which carries
  phones' connections to the Mac. The TLS above runs through it end to end, under the same pinned
  key, so the relay sees neither tokens nor content. It does see your install id, device ids, both
  ends' IP addresses, and when and how much data moved. It can refuse or drop connections. A stolen
  relay credential gets a TLS stream to the Mac and nothing else. Failed-attempt limits count all
  tunnel streams as one source, so opening new streams earns no new tries.
- **Tokens.** A paired phone gets a random token once. The Mac keeps only its SHA-256, in a
  Keychain item (`AfterFirstUnlockThisDeviceOnly`), never in a file. Unpairing a phone closes its
  sockets at once, also when the Keychain can't save the shorter list yet: Side A keeps the phone's id in its preferences
  (`remoteRemoved`), lets it in no more, also after a restart, and tries the save again every minute. The relay
  is asked to forget the phone until it answers, and the ids still waiting for that are kept in Side A's preferences
  (`remoteForgetting`; `relay-forgetting.json` in `sidead`'s folder). Unauthenticated requests are limited to a burst of 5, then 10 a minute, with a
  one-minute lockout; each phone is limited too.
- **A stolen token can read.** A stolen device token can read transcripts, images and search without
  a signature, until the phone is unpaired in Settings › iPhone on the Mac.
- **A token alone can't run anything.** The calls below that run or change something also need a signature from a key in the phone's Secure
  Enclave: the unlock key (usable while the phone is unlocked) or the confirm key (Face ID or Touch
  ID). The Mac checks every signature against the exact call, within two minutes, once. "Once" is kept in
  memory: a header captured in the last two minutes could be sent again right after the Mac app relaunches. See the table
  under "What each call needs". A phone too old to sign is told to update (426).
- **What a phone can do** is what the Mac's island can do, within those rules. Photos from the phone are re-encoded
  without metadata (location included), stored at mode 0600 under
  `runtime/uploads/`, and deleted after 7 days, the next time a photo is added there or on the Mac. Hosted sessions start only in folders your
  recent sessions used. A phone's terminal view is its own tmux client. It sets the window's size
  only while no terminal on the Mac has used that session in the last minute. Replies with an idempotency key are recorded in
  `remote/idempotency.sqlite`, so a retry never runs twice. A first prompt starting with `-` is
  refused, and prompts follow `--` on the agent's command line, so a prompt is never read as a flag.
  Model and effort must be one plain word.
- **Files.** A paired phone can open a file in a live session's folder, with its token alone, as it reads the
  transcript. The real path, symlinks followed, must be inside that folder's real path; only regular files of at
  most 20 MiB with no other hard link go (a link inside the folder can be any file on the Mac), and never `.env*`, `*.pem`, `*.p12`, `*.pfx`, SSH key names (`id_rsa*`
  and the like), `.netrc`, `.npmrc`, `.pypirc`, `.git-credentials`, or anything under a folder named `.git`, `.ssh`,
  `.aws`, `.gnupg`, `.docker`, `.kube`, `.codex`, `.azure`, `.gcloud` or `.terraform`, nor other key and credential
  files (`*.key`, `*.p8`, `*.tfstate`, `auth.json`, `credentials*`, `service-account*`; `FileReads` holds the list).
  The folder list names none of these, and Changes gives such a file's name without its lines, new, committed or renamed. What an
  agent itself read or wrote is in its transcript, which that token reads too.
  Nothing under `~/Library`, `~/.claude`, `~/.config` or the home folder's own sign-in folders goes, whatever the
  session's folder, and from a session whose folder is the home folder, above it or inside one of those, nothing
  whose path has a hidden part, so sign-ins,
  shell history and Side A's own keys stay on the Mac. The list is names, not contents: a secret in an ordinary
  file inside a project goes as the transcript would show it. A refusal is logged without the path.
- **Screen on iPhone** shows the Mac's whole display, or one window, as live video: everything on it, including
  other apps, notifications and anything typed into them. It is off until turned on at the Mac in Settings › iPhone ›
  Screen, and its clicks and typing are a second switch, also off. Each opening of `/v1/ws/screen` needs a fresh Face ID
  signature whose subject is the mode (`view` or `control`), so a signature to watch never lets the phone click; control
  also asks the phone's owner first, as terminal typing does. One device watches at a time; a new one replaces it.
  macOS's own Screen Recording permission gates the capture (Side A never asks for it because of a phone, only when you
  turn the switch on or click Allow at the Mac; it then opens that list in System Settings and reads where its window is,
  so a bar with Side A's icon to drag in can sit over it), and its recording indicator shows while a phone watches, beside a line in Side A's menu
  with End. Clicks and keys are posted only with Accessibility allowed, the Control switch on, the socket opened for
  control, a stream running and the Mac's screen unlocked, at most 30 a second. Capture runs only while a phone is
  connected and reporting each second; six seconds of silence, the app going to the background, the socket dropping, the
  switch going off, Remote stopping or the Mac sleeping each end it, and the capture lives inside Side A's process, so it
  ends with it. The log (`remote.log`) records each opening and its end with the connection number, a six-character
  device id, the mode and the route; never frames, window titles, typed text or click positions. Frames go over the
  same TLS as everything else, and over the relay inside that TLS, so the relay sees only their size.
- **Dictation.** The phone's mic records only after you tap it and asks for the microphone the first time. The recording
  (AAC, mono, 16 kHz) goes from the phone to the Mac over Remote's TLS, and from the Mac to the speech-to-text provider
  set in Settings > iPhone > Dictation (OpenAI), with words to listen for: the session's project name, the session's
  title as the phone shows it, and the names of files git lists for the session's folder. No file names go when the
  folder isn't a git repository or is the home folder or above it, and the folder is never walked for them. The
  provider's API key is entered on the Mac, or sent once from a paired phone (Calls, below), kept in Remote's Keychain
  service (`AfterFirstUnlockThisDeviceOnly`), shown masked and never sent to the phone. Nothing is stored: the Mac holds the audio and the words in memory for the one
  request, through an ephemeral URL session, keeps no idempotency record of it, and logs only the length, size, model,
  time taken and outcome. Each phone may have one recording in flight and 120 an hour; past that the Mac answers 429
  `transcribe_limited` and the phone transcribes on its own. On the phone the recording sits in the app's temporary
  folder until its words are in the field, it is discarded (× or New Session's Cancel), or New Session starts without
  it. One that neither the
  Mac nor the phone could transcribe stays there, under the session's id or New Session's draft, so that field offers
  Retry and Discard when it next opens; the first dictation field shown after each launch deletes any recording older
  than a day. When the Mac can't transcribe, the phone does it on device with Apple's speech framework, and nothing
  leaves the phone. The words are never sent by themselves: they land in the message field to edit. Test, on the Mac,
  sends a phrase the Mac speaks itself, encoded through a temporary file deleted at once, only when pressed. What the
  provider keeps is its own policy.
- **Calls.** Off until you turn on Call sessions from iPhone in Settings > iPhone > Calls, or from the phone (its
  Settings, or a session's Call button), which needs the same OpenAI key as dictation; the key never leaves the Mac. Starting a call needs the phone's unlock key, signed over the session
  and the exact WebRTC offer. During a call the phone's microphone audio goes straight to OpenAI's Live API over WebRTC,
  and the voice's audio comes straight back; neither passes through the Mac or the relay. The Mac creates the call with
  its key and holds OpenAI's control connection for it, which also receives a copy of the call's audio both ways: the
  Mac drops those messages by their type before reading anything else in them, and never decodes, keeps or logs them.
  What the call needs to understand you goes to two places. OpenAI's voice model gets the session's title, folder,
  agent and status and a digest of its recent transcript, and hears what you say. The delegate that decides what to do
  gets the same digest, the call's transcript so far and the last instruction: that is Claude, run on this Mac by your
  own `claude` command on the Claude login Side A holds for this Mac, with no tools, no MCP servers, no slash commands,
  none of your settings, hooks or plugins, no saved session, in a new empty folder that is deleted when it exits and
  never your project. One such `claude` serves the whole call: it starts with the call, and ends with it, on any
  failure, and when Side A quits (it reads the end of its input then); one that offers a tool or MCP server anyway
  decides nothing. For a request Claude can't decide within 4 seconds, for the rest of a call after it fails twice in
  a row, and with no usable Claude login, OpenAI's delegated model (`gpt-6-luna`) decides through the same key. Side A asks OpenAI not to store any of it (`store: false`); what OpenAI and
  Anthropic keep is their own policy. The relay carries only the encrypted set-up and the call's state when it is the
  link in use, never audio. The Mac never types for a call: an instruction becomes words the phone signs and sends as
  an ordinary reply, by itself unless the reply needs Face ID (a `!` command, or a permissive session or one whose
  mode Side A can't read), which waits for you on the phone. Side A reads a session's mode only from what the agent
  recorded (Claude's transcript and hooks, Codex's app server or rollout); one it can't read is never taken for a safe
  one. Nothing is approved by voice: not permissions, plans, mode changes or stop. Because the session's own
  output reaches the models, text in it could steer them into an ordinary-looking instruction that the phone sends
  without a tap; the voice says what it sends, and it lands in the transcript like any message. A call that can't start
  is told to the Mac in one line for its Remote log: the step it stopped at and a short error code, never what was
  said, the offer, a title or a device's name. Removing the phone, turning Remote or Calls off, the Mac going to sleep
  or the key being removed or replaced ends its call, one still starting included: that start is refused and the Mac hangs up the
  session it made.
- **Setting calls up from the phone.** Only from a Mac with `call.setup`. Reading Calls (on or off, the voice, and
  whether the Mac has a key, never the key) needs only the pairing; turning them off or picking the voice needs the
  unlock key, and turning them on the confirm key after Face ID, as calls spend the user's OpenAI credit (never from a
  linked computer, whose confirm key is software). Turning them
  off from any phone ends a call in progress, as the Mac's own switch does. The phone can send the OpenAI key: it is
  signed by the confirm key after a Face ID that names the Mac, over the key's SHA-256, and goes once over the paired
  connection's pinned TLS (inside the relay's tunnel when that is the link). The Mac refuses one that isn't exactly
  what was signed, and any from a linked computer; checks it with OpenAI by transcribing a short phrase it speaks
  itself (as Dictation's Test does), in an ephemeral session that gives up after 25 s; and saves it only if OpenAI took
  it, the check ended within 40 s (before the phone stops waiting, so a key is never saved behind a phone that gave
  up), and the phone is still paired, in Dictation's keychain item, through Dictation's own store. Removing it needs
  the same: the confirm key after a Face ID over `key:remove`, never a computer; it deletes Dictation's key too. The key
  is never in an answer, a log line or the idempotency record (which keeps the body's SHA-256 and the answer; a test
  sends one through the server with the record on disk and finds it in none of its files). remote.log says a key from
  a six-character device id was saved, wasn't and why, or was removed. On the phone the key exists only in memory, in
  the field: it is pasted with the system's Paste button (the app never reads the pasteboard otherwise and never writes
  to it), is never written to disk, and is shown only masked. The app never asks iOS to save it: the field is a secure
  field with no username beside it and no password content type (iOS may still show its Passwords button over the
  keyboard, as on any secure field). After a refusal it
  stays in the field so it can be corrected, and while the Mac is out of reach it waits there and goes once the Mac is
  back; it is gone once the Mac takes it, when setup closes and when the app goes to the background. Voice samples:
  the first time the phone asks for one, the Mac sends OpenAI's speech endpoint (`api.openai.com/v1/audio/speech`)
  the voice's name and one fixed sentence with the key; for a voice that endpoint lacks, it opens a live session on
  `wss://api.openai.com/v1/live/sessions` with the key (`store: false`), sends silence and the same fixed sentence to
  be read (the catalogue's own voice name, never the phone's string), and ends it: closed once it has spoken or
  within 20 s, 6 s if it never begins, and hung up by its id (`POST api.openai.com/v1/live/sessions/{id}/hangup`)
  whenever it ended without OpenAI saying it closed, including when the Mac sleeps or Side A quits. Nothing from the
  phone goes into either. It keeps the audio (at most 1 MiB) in memory and in `remote/call-samples` in the Side A
  folder (0700, files 0600), with when live samples started and which failed (`live-samples.json`). Making a live one
  needs the phone's unlock key, signed over the voice; one already made needs only the pairing, and nothing is made
  while a call is on or starting. The phone fetches the page's sample, and its neighbours' only if already made, and
  keeps them in its caches. Live samples are made at most 12 an hour and 36 a day, across relaunches, and a voice whose
  sample failed is not tried again for an hour unless the user taps Retry (signed for a retry). Setting the Mac's clock
  back doesn't clear those limits (a date ahead of the clock counts as now), and a ledger that can't be read counts
  that hour as spent and is written afresh.
- **Hands-free in a session that runs without asking.** Calling a session Side A reads as running without asking
  (bypass permissions, auto, don't ask; for Codex full access, never asking, Approve for me) asks Face ID once, with a
  prompt that says what it grants: sending that call's spoken instructions to that session without confirming each
  one (the session's title shown as one plain line, without quotes). Granted, the Mac lets each instruction the voice
  hands over be sent with the unlock key instead of Face ID, but only for that call, that session and that phone; only
  for the one instruction waiting on the call, with exactly those characters, from the turn it was made in; only in a
  form that doesn't reach the agent before the voice said it would (one for after the agent's turn never goes as a note
  or into the running turn); only once, under the first request that names it; only while the Mac still reads the
  session as running without asking; and only on words of your own that reached the Mac in the last 15 seconds, on a
  clock that can't be set back, at the end of a turn the voice handed over, one instruction per turn. Words the voice
  answered before the point in the call its hand-over names don't count; words it answered after that point still do,
  for those 15 seconds. Nor do words heard while the voice was still speaking when it went on more than a
  second after them (its own speech coming back through the speaker). The grant is held in memory, never stored, and
  ends with the call (which ends when the app leaves the foreground or the phone locks), when you tap "Sends without
  confirming" on the call screen, or when the Mac reads the session's mode (every second, and at each instruction and
  reply) and can't find the session, can't read the mode, or reads one that asks before it acts; once ended it never
  comes back during that call. A mode that changes and changes back between two of those readings isn't seen. An
  instruction it queued for the end of the agent's turn is saved as signed with the unlock key and goes only while that
  call's grant still holds; otherwise you get it back unsent. `!` commands (also with a mark or an invisible character
  joined to the `!`), `/` commands (such as `/logout`), text with hidden characters, keystrokes, a session whose mode
  can't be read, and any tap on the phone still take Face ID. What it does not protect against: it can't tell who is
  speaking, so anyone else in the room, or a voice on a TV that isn't the call's own, counts as you, and so can the
  voice's own words picked up as it finishes a sentence or just after; and it can't tell whether an instruction matches
  what you said, so text in the session's
  output can still make the voice propose an instruction of its own after you speak, and in a session that runs
  without asking the agent acts on it with no prompt of its own. The voice says what it sends, and each instruction
  stays on the call screen with Take Back until the agent reads it. Decline the Face ID, or tap the notice, for any call
  where that isn't acceptable. `remote.log` records a
  call's start and end, its length and billed seconds, each delegation's action name and timing, and each proposal's
  id and state; never audio, what was said, or an instruction's words. A call ends when its phone stops renewing it,
  the phone is removed, the key is removed, Calls or Remote is turned off, the Mac is about to sleep, after 20
  minutes, or past 60 minutes in an hour.
- **Answering by itself.** With Autopilot's answers on, a question whose every part has an option
  marked recommended is answered after a minute. The agent writes that mark itself, so plans are
  never approved this way, and the answer tells the agent you haven't seen the question.
- **The log.** `remote.log` is readable only by you, holds one line per event, and shows a paired
  device's name with its control characters escaped. Each push decision is one line (`push kind=request
  id=5e6f7a8b device=ab12cd decision=suppressed reason=watching`, or `decision=sent … relay=ok`), with the
  kind, a short id, the first six characters of the device id, the reason and the relay's word; never a
  token, a key or any words from a session.
- **Stalls.** When Side A's main thread, or a pool its work runs on, goes 10 seconds without running anything,
  Side A writes one line to `remote.log` and runs `/usr/bin/sample` on itself, and on nothing else, for one second,
  into `~/Library/Logs/SideA/hang-<time>-<what>.txt` (mode 0600). The file lists what each of Side A's threads was
  running: function names and the libraries they come from, none of Side A's data. At most one is taken an hour for
  each kind of stall, each is cut to 2 MB, and only the newest three are kept. The demo never takes one. Side A never
  quits or restarts itself over a stall; while one lasts, a paired phone that connects gets the greeting and state Side A
  last built, kept in memory only, and its other requests are answered `busy`.
- **Pending pushes.** `remote/pending-pushes.json` (mode 0600, in Side A's data folder) lists which paired
  phones show a request, question or plan notification, by its collapse id and device id, so a relaunch can
  replace notifications nothing can answer. It holds no words from a request and is removed once they are
  replaced.
- **Previews.** Previewing a session's dev server makes Side A forward requests to that one port on
  `127.0.0.1`, through its own pinned listener, never Tailscale Serve. Each preview has a random
  credential in its URL, which becomes a `Secure; HttpOnly; SameSite=Strict` cookie. The
  credential opens only that port, never Remote's API. Requests from other sites' pages are
  refused. A preview ends after 30 minutes, when the session stops listening, when the phone
  closes it, or when the phone is revoked.
- **The relay tunnel** is on by default wherever the Mac has a relay. When LAN and Tailscale don't
  reach the Mac, the phone connects through the same Worker, and what crosses is the phone's pinned
  TLS to the Mac, so the relay can't read it. Each direction is rate-limited, and each install has a
  daily allowance.
- **Notifications** go through Side A's push relay (`push.getsidea.com`, a Cloudflare Worker that
  holds the APNs key):
  - Each request is signed with an Ed25519 key kept in your Keychain.
  - Each notification is sealed for one phone with ChaCha20-Poly1305, under a key the phone and
    the Mac derived at pairing (X25519 and HKDF). The relay never sees that key.
  - The relay sees push tokens, timing, the kind of notification, a collapse id and ciphertext.
    Collapse ids are request and turn ids, except that health and limit notifications use session
    and account ids. A short id is sent as it is, so the relay can read those.
  - Live Activity updates carry only counts, times, a random request id and, for the session in
    focus, a tag only that phone can make (an HMAC of the session id under a key derived from its
    push key; never the session id or its words), because iOS shows them without decrypting
    anything. A session keeps its tag for as long as the phone stays paired, so the relay and Apple
    can tell that two updates name the same session, and for how long it worked, without learning
    which session it is; another phone's tag for it differs. The phone puts the title, step and
    summary to the tag from what it already decrypted, in its App Group's
    `Library/Caches/activity-focus`: out of backups, protected until first unlock, removed after a
    day unwritten, and kept only while that Mac's Live Activity is on.
  - A finished turn's summary, the agent's last words, leaves the Mac with anything shaped like a
    key or token redacted, as error text does.
  - The relay accepts a phone's token only after that phone proves it receives pushes there. Apple
    offers no such proof for Live Activity tokens, so each one stays with the first proven phone to
    use it, and sends from any other phone's registration are refused.
  - For the tunnel, the relay sees the install id, device ids, each phone's secret hash, when and how
    much crosses, and at Cloudflare's edge both ends' IP addresses.
  - A push that didn't come from the Mac can still show its own words on the Lock Screen, since iOS runs the Service
    Extension only when the push asks. It can't be acted on: buttons work only when the notification's title, subtitle, body
    and category are exactly what the phone derives from the sealed payload it opened, and the long-press card shows only that
    payload. The signature names the request, not its words, so this check is on the phone. With several computers paired
    the subtitle starts with the name of the one asking. The check covers that name as the phone wrote it, so a changed or
    missing one stops the buttons and renaming the computer later doesn't; the answer goes to the computer whose key opened
    the payload, never to one looked up by name.
- **On the phone.** The app lock sits in its own window above every sheet, and a locked app signs and answers nothing; a
  notification's answer or Reply relies on iOS's own unlock instead. The app switcher sees a cover, not a transcript. Requests show
  bidi, zero-width and control characters as visible escapes, whatever the Mac sent, and one with any loses its swipe and Lock
  Screen Allow.
- **Remove Side A** tells each linked computer to forget this Mac, and deletes the links to them, the OpenAI key, the paired
  phones, the TLS key, the relay key, the idempotency records and the Mac's registration at the relay.
- **Rotation from the phone.** Every route below needs a paired device's token, and a removed device's token and keys stop working at once.
  `GET /v1/usage/outlook` needs the token alone: it reads the same usage the account list does, summed, with no email, token or session in it.
  `POST /v1/accounts/{id}/priority`, `POST /v1/accounts/{id}/auto`, `POST /v1/rotation/swap-at` and `POST /v1/rotation/follow-fable` also need a signature from the
  phone's Face ID key. The signature covers this Mac, this device, the purpose `rotation`, the exact change and the time. It lasts two minutes and works once, and
  the phone's other key isn't accepted. A token alone changes nothing. Each is written to `autopilot.log`, without any session's words. `POST /v1/rotation/pool` is
  always refused: Pool mode changes only on the Mac, because it decides where every `claude` command in Terminal sends its token.
  Rotation pushes hold account names and a limit's numbers, sealed per device, so the relay sees only the category `ROTATION` and a fixed collapse id. `runtime/rotation.json`, readable only by you, holds account names, folder names and session ids, no titles or prompts.
- **The demo** (`--demo`) keeps Remote's keys and phones in memory and uses no relay unless
  `SIDEA_RELAY_URL` names one.

### What each call needs

The Mac enforces this. "Unlock" means a signature by the unlock key or the confirm key; "Face ID"
means the confirm key only.

| Call | Needs |
| --- | --- |
| Deny a request without a message, or hand it back to the terminal | Token |
| Deny with a message, which the agent reads as yours | Unlock; Face ID if the session is permissive or didn't say its mode, over those words |
| Allow a read inside a project of prose, a picture or source, outside hidden folders and not named for settings or secrets; a Glob, or a Grep that doesn't show matching lines, there | Token, so it can be answered from the Lock Screen |
| Allow any other read, any edit, patch or new file, a Grep showing lines, any command, MCP tool, web fetch, unknown tool, or a request with hidden characters or padding | Unlock |
| Allow anything flagged destructive; trust a folder; move the Mac's login; turn Autopilot or its answers on or off; open a terminal; watch the screen, or control it | Face ID |
| Allow while switching mode, or Always | Unlock; Face ID if it enters a permissive mode |
| Change a session's settings | Unlock; Face ID if it enters a permissive mode (`bypassPermissions`, `auto`, `dontAsk`, or any mode Side A doesn't know) |
| Reply, restart or continue | Unlock; Face ID if the session is permissive or Side A can't read its mode (for Codex: no sandbox, never asking, Approve for me, or a sandbox that lets it write outside its folder or reach the network) |
| Reply starting with `!` (its first character past spaces and invisible ones, a mark joined to it or not) | Face ID |
| Keystrokes (`keys`) | Face ID, always |
| Start a session | Unlock; Face ID for a permissive mode or a prompt starting with `!` |
| Turn calls off, pick their voice | Unlock |
| Turn calls on | Face ID; never from a linked computer |
| Make a voice's sample with a live session (one already made, or a speech-endpoint one, needs none) | Unlock, over the voice |
| Send the Mac an OpenAI key | Face ID, over that key; never from a linked computer |
| Remove the Mac's OpenAI key | Face ID; never from a linked computer |
| Start a voice call | Unlock, over the session and the exact offer |
| Start a voice call that sends its instructions without confirming each one | Face ID, over the session, the exact offer and the grant |
| Reply with an instruction a call's hands-free grant covers | Unlock, only from the phone holding that call, once, for the instruction waiting on it with the same characters, never a `!` or `/` command |
| Quit, quit idle, end a hosted session, stop a server, open a preview, compact, review, Mac settings, archive, restore, remove a worktree, move now, rekey push | Unlock |
| Rename a conversation, set a session's checkpoint, change Quick Commands: words the `sidea` command shows to agents, and a running session is told its new name | Unlock |

These need only the token, and why:

- **Reads** (sessions, transcripts, images, search, usage, setup, diagnostics, a session's files, folders, Changes and pull
  request, Quick Commands, Doctor): a phone's Lock Screen
  widgets and background refresh read them. A stolen token exposes all of it until you unpair the
  phone in Settings › iPhone.
- **Uploads:** a photo runs nothing until a signed reply or start refers to it. Each phone holds at
  most 500 MB until its photos expire after 7 days, then gets a clear refusal.
- **Calls' settings and voice samples:** the settings say only whether there is a key. A stolen token alone could make
  the 10 speech-endpoint samples, each once and kept (a fraction of a cent each), and fetch any sample already made; it
  can't make a live one, which needs the unlock key. With the unlock key as well, live samples are capped at 12
  sessions an hour and 36 a day of at most about 22 s each (most last a few seconds): at worst 13 minutes a day, about 65
  cents at the Live rate.
- **Transcribe:** it changes nothing on the Mac and answers only the words of the recording sent with it. A stolen
  token could spend the Mac's speech-to-text credit until you unpair the phone, at most 120 recordings of up to 5
  minutes an hour, one at a time.
- **Interrupt and delete a queued note:** they only stop or withdraw, and must work at once. An interrupt's
  `resend` types again only what that stop took off the prompt: words a signed reply already sent.
- **Pin or archive a past conversation, clear a checkpoint, draft a handoff:** bookkeeping that can be undone. A
  draft runs nothing until a signed restart uses it.
- **Snooze, mute or mark a session read, set its checkpoint, mark files viewed and note lines in Changes, Show on Mac:**
  they change what the lists and that sheet show, and Show opens a tab on a session that already runs. A session gets
  none of it until you send those notes, as a reply. A stolen token could hide that a session waits, or word a checkpoint, until you unpair the phone.
- **Quick Commands:** the whole list can be replaced. Choosing one puts its words in the message field, where they are read
  and sent like any other: from a phone that is a signed reply.
- **Read a handoff's prompt** (`GET /v1/handoffs/{id}`): it is the first prompt of a session the phone
  can already read. Only an id Side A recorded is served, from the file it named; the phone never
  sends a path.

**Handoff files.** Handing a session off to the other agent (Claude to Codex, or back) writes the
whole handoff, nothing left out, and the prompt as sent to
`~/Library/Application Support/SideA/handoffs/<id>.md` and `<id>.sent.md`, mode 0600, outside any
repository, with a small `<id>.json` naming the two conversations, agents and models. They hold the
session's goal, branch, changed file names and diff stat, its plan, recent turns and the message you
typed: the same words its transcript already holds. Side A deletes them after 30 days. The bridge's
index keeps only the link (conversation ids, agents, models, time and the file's path), never the
text, and nothing of a session's content goes into the logs.
- **Close a preview, push diagnostics, check for an update, remove this device:** each changes only
  the phone's own link, and runs nothing.
- **Renew, read back or end a voice call, tell the Mac what became of a proposal, or turn a call's hands-free off:**
  only from the device that started the call, and none of them sends anything to the session: an instruction reaches
  it only as that phone's signed reply. Turning hands-free off only takes the grant away.
- **Register push:** the phone sends this on every connection, including background refresh on a locked
  phone, where its unlock key can't sign. So a stolen token can silence that phone's notifications or
  change what it wants to hear about, until you unpair it. It runs nothing and reads nothing.

## Moving a session to another computer

Design: `docs/moving-sessions-prd.md`. Two linked computers each hold a token for the other's Remote server, a
relay device secret and two signing keys for calls to it, kept in a Keychain item of their own ("Side A linked
computers") beside the paired devices. Each lists the other under Settings › Computers, also when only one of them can reach
the other, and can unlink it; unlinking on one tells the other. **A linked computer can start sessions on the other, which is the ability to run commands
there**; the link sheet and the Pair prompt say so. The move and standby routes answer only a device that paired
as a computer, never a phone's token, and a Mac with Accept Sessions off refuses them all.

- **What is sent**, over the same pinned TLS a phone uses, straight to the other computer (or through the relay
  tunnel, which carries that TLS and sees neither tokens nor content): the conversation's transcript (with its
  subagent and tool-result files and Claude Code's memory folder for that project), and the folder's git state as
  a bundle: the commits the other computer lacks, the index, and the working tree with untracked files. Ignored
  files are not sent, except a project's ignored `.env` files when Include Ignored .env Files is on. A transcript
  holds whatever the agent read or printed, and a repository's history holds whatever was committed to it,
  secrets included.
- **A login can go with the session.** When the other computer is not signed in to the account the session runs
  on, the account's stored login (Claude Code's credential item, or Codex's `auth.json`) is sent with the request
  to start the session, and the sheet says so before anything stops. A login lives on one computer at a time:
  the sender first moves it out of its slot into an item of its own ("Side A login held …"), so no session and
  no renewal reads it; deletes that copy only when the receiver says it stored the login; and puts it back when
  the move does not happen. While the outcome is unknown the copy stays held and unused. The receiver stores the
  login as an ordinary account, and deletes it again if the session then fails to start. The computer's own
  login, the one its terminals use, is never sent, and neither is a login another session on the sender is using.
  A login goes only to a computer you linked, and to no service.
- **What is written on the receiving computer**: a new worktree at `<repository>/.sidea-worktrees/<name>` on a
  new `sidea/<name>` branch, or a new clone under `~/Side A`; the transcript under `~/.claude/projects` or the
  Codex `sessions` folder; a login when one came; and a journal and the files in transit under `runtime/moves` in
  Side A's folder. An existing checkout's files are never changed, and a transcript already there is replaced
  only by one that continues it.
- **What is changed on the sending computer**: a private ref under `refs/sidea/moves/` while the move runs
  (removed after; the branch, index and stash are not touched), and the transcript is moved into
  `runtime/moves/away` while the session is on the other computer, so the CLI cannot resume it in two places.
- **Not sent**: MCP sign-ins held outside the login item, SSH keys, git configuration and hooks, and ignored
  files other than the `.env` files above.
- A session arrives asking before it acts: modes that run without asking do not travel.
- **From the phone**, a move needs Face ID: the request is signed with the key behind it, over the session and
  the computer it names.
- **Standby.** With a standby chosen, a checkpoint of each hosted session (the same files a move sends, never a
  login) goes to that computer when the session's turn ends, at most once a minute. It is kept under
  `runtime/moves/standby` there, readable only by you, and nothing of it is placed where a CLI or a checkout
  would find it until you continue it as a copy, which needs Face ID from the phone. Only the newest checkpoint
  of a conversation is kept, a checkpoint is deleted after 30 days, and turning Standby off deletes what was
  sent. A checkpoint is source code and conversation at rest on a second computer.

From this Mac, a linked computer's hosted sessions can be listed, started, ended and typed into. Each start, end
and terminal is signed with this Mac's key for that computer, over the same pinned TLS, and while the session
list is open Side A asks each linked Mac for its sessions every 20 seconds. Opening one in a terminal writes
`runtime/sidea-remote`, the script the tab runs, and a folder `runtime/rt/<id>/` (0700) with two Unix sockets
(0600) and a SQLite file of keys typed but not yet acknowledged. The folder is deleted when the tab closes, and
leftovers are removed the next time a tab opens.

**After This Turn and Now.** A move asked for while a session works is kept in `runtime/moves/waiting.json` (0600)
until it starts, is cancelled, or lapses after two hours, and both computers are asked again before anything stops.
Now presses Esc in the hosted session's pane, as Stop Now does, which cuts off the tool call in progress; if the
session isn't idle within 30 seconds, nothing moves. From the phone, the Face ID signature also covers when the
session goes, and cancelling a waiting move (`DELETE /v1/moves/{id}`) needs only the device's token: it only keeps a
session where it is. **Move and Sleep** releases Side A's power assertion, asks the keep-awake helper to give sleep
back if it was holding it off, and runs `/usr/bin/pmset sleepnow` (no privileges needed) once every session has moved
or failed.

The `sidea` command reaches the running app over a Unix socket, `~/Library/Application Support/SideA/runtime/cli/app.sock`.
The socket is mode 0600 in a folder only you can open (0700), and Side A drops any connection from another user. It
accepts one line per connection. The existing `attach <session>@<computer>` and `list` commands (1 KiB)
return the socket folder for a terminal or the names, agents and folders of linked sessions.

**MCP** uses a separate `mcp` JSON request on that socket (64 KiB). Access is off by default, stored in
local preferences per computer and link, and checked in the app. Read Only shares computer names and IDs,
recent project names and paths, hosted session identifiers, status, activity and checkpoints. Activity and
checkpoints have common secret patterns removed. All these fields can still contain sensitive or untrusted
text. The MCP client can send results to its own provider. The broker returns no account records, pairing
credentials, transcripts, terminal contents or permission details.

Start and Message lets **any process running as you** use those MCP operations on that computer. A stdio
client must also start the server with `--allow-control` to see and use them. This flag restricts that process
only. These settings do not restrict other local commands such as `attach`. Prompts can consume quota and
lead to commands and file changes. Codex inherits the destination's configured permissions, which may include
full access. Local automation and agent rules still apply. The broker does not grant folder trust, answer
requests, send raw keys or change permissions. It refuses to message a session with an open request, unknown
mode or a mode that requires biometric confirmation. Linked operations use the existing pinned Remote
connection and only the unlock key for writes. Local stdio adds no port or cloud service. Switching access
off blocks new calls and cannot recall work already sent. See [MCP setup](docs/mcp.md).

**Optional HTTPS gateway.** Running `scripts/sidea-cloud serve` starts a separate process. Its launcher uses
uv to install locked dependencies in `mcp_gateway/.venv` and may download Python. By default the listener
binds to loopback for a dedicated HTTPS proxy. A non-loopback bind requires a certificate and key.
`--tailscale` starts a public foreground Funnel and may make the Mac and tailnet names visible in public
certificate records. A proxy that terminates TLS can see the authorization flow, bearer tokens, prompts
and results. Use a trusted proxy and disable request logging. This gateway never publishes the Remote port.

The provider receives tool results and sends prompts on your behalf. Only the Claude and ChatGPT callback
URLs in `mcp_gateway/oauth.py` can register. A callback identifies the service, not the user. Begin from your
own account and enter the five-minute Mac code only at your gateway's HTTPS origin. Before approval the
user picks computers and access levels for this connection. The app still checks current access on every
operation. Turning access off and back on can restore existing grants for the same link. Disconnect a grant
to revoke it. A new link requires new consent.

The gateway uses OAuth authorization codes with S256 PKCE. Access tokens last up to an hour. Offline grants
last up to 30 days with rotating refresh tokens. Restarting drops registrations, grants and the last 100
write records (time, grant ID, client, computer, operation and outcome). The gateway keeps no prompt log.
The local `runtime/cloud/admin.sock` socket in Side A's data folder is private to your account. Processes
running as you can issue pairing codes, inspect grants and activity, and revoke grants. These operations
have no public route.

Before storing a Claude login that arrives with a moved session, Side A checks whose it is with the same profile
request sign-in uses. A login it can't check is not stored. A standby copy removes the transcript it unpacked under
the original conversation's id, in `~/.claude/projects` or the Codex sessions folder, once the copy runs under its own id.

## Linux and Windows (`sidead`)

`sidead`, the headless daemon for Linux and for Windows through WSL 2 ([docs/ports/linux.md](docs/ports/linux.md)), speaks the
same wire as the Mac and holds the same line: every call in the table above needs what it needs there.

**Files.** It writes its state folder (`~/.local/state/side-a`, mode 0700, secrets in 0600 files: the TLS key, the relay key,
the paired phones' hashed tokens), accounts you add under `~/.local/share/side-a/accounts`, the bridge's runtime under the state
folder (a `tmux.conf` and per-session launch scripts), and the service's `~/.config/side-a/sidead.env` and
`~/.config/systemd/user/sidead.service`. The installer puts the binary, the bridge and `uninstall.sh` under `~/.local`
(`/usr/bin` and `/usr/share/side-a` for the `.deb`). It never edits `~/.bashrc`, `~/.zshrc`, or the settings in `~/.claude` and
`~/.codex` by itself, and never refreshes a login: a Claude account is a folder started with `CLAUDE_CONFIG_DIR`, and its token is
read only to ask for its limits. A login and a transcript are written or moved only with a moved session (**Moving sessions**
below). `uninstall.sh` removes everything above except the state folder, which `--purge` also removes.
`install.sh` also turns on lingering for your user (`loginctl enable-linger`), so your systemd services, `sidead` among them, keep
running after you log out. `--no-linger` skips that. `uninstall.sh` leaves it on, because your other services may need it by then, and
prints the command that turns it off.
The one file outside the state folder it will change is Claude Code's `settings.json`, and only when you run `sidead hooks on`:
see **Permission requests** below.

**Network.** The TLS 1.3 listener (port 47800; the tailnet and loopback unless `--lan`), pinned by the phone to the daemon's key.
By default it also keeps one outbound connection to the relay at `push.getsidea.com`, as the Mac does, which is what lets the
phone reach it from anywhere and carries push; `--no-relay` (or `SIDEAD_RELAY_URL=off`) turns that off, and `--relay URL` names
another. A relay install is an Ed25519 key the daemon made, registered with no name or machine details; the relay moves bytes
it cannot read. One request per Claude account to `api.anthropic.com` every three minutes, and no sooner than a minute after the last when a phone
asks or the network was away; each `sidead accounts` asks once too. It goes with that account's own token, for its limits. For a move or an unlink, pinned TLS to a linked computer's own listener on the addresses its link names (never
through the relay). `install.sh` from getsidea.com downloads one tarball and its SHA-256 sums from the public releases repository
on GitHub (and asks `api.github.com` for the latest version), and installs nothing when the sum does not match.

**Permission requests (Claude Code), opt in.** `sidead hooks on` adds one `PermissionRequest` hook, marked `side-a-island`, to
`settings.json` in Claude Code's folder (`$CLAUDE_CONFIG_DIR`, else `~/.claude`) and in the folder of each account added with
`sidead accounts`, beside your own hooks and with your formatting kept; it adds no other hook, and the Stop, tool-call and
model-switch hooks the Mac's island adds are not added. `sidead hooks off` removes every hook with that mark, in those folders and in
the ones it remembers from `hooks on` (`hooks.json` in the state folder), and leaves the rest as it was; `uninstall.sh` runs it
first, and a `.deb` removal does not, so run `sidead hooks off` before `apt remove`. The hook is the Mac's `island_hook.py`, run by
a launcher in the state folder with Python in isolated mode (`-I -S`). It talks to the daemon over a Unix socket,
`<state folder>/root/runtime/island.sock` (the folder mode 0700, the socket 0600), and the daemon accepts a connection only from a
process of the daemon's own user (peer uid check through `SO_PEERCRED`). The hook sends the request (tool, command or diff, folder,
session id) and gets back allow, deny, an "always" rule, or "ask in the terminal"; the daemon takes those from a paired phone's
answer, which needs the same signatures as on the Mac. With the daemon stopped, the socket missing or anything failing, the hook
exits at once printing nothing, and Claude Code asks in its own terminal. A request is also handed back to the terminal after two
minutes for a headless run (`claude -p`), when the session leaves "waiting" or its process ends, and when the daemon stops. Questions
and plans are always handed back; the phone does not answer them on Linux yet. Codex is not hooked.

**Replies into your own tmux.** A paired phone's reply, with the same signatures as any other, can also go into a session you started
yourself in your own tmux server. To find its pane, the daemon reads that process's environment, terminal and
parents in `/proc` and uses only `TMUX`, `TMUX_PANE` and Side A's own mark. It reads the pane's screen, and pastes the reply and presses
Enter only while the session is idle and its prompt is empty. It never ends or resizes such a pane.

**Moving sessions.** As in [Moving a session to another computer](#moving-a-session-to-another-computer), with these
differences. **A device that paired as a computer can start sessions on this one, which is running commands as you**;
`sidead computers` lists them and `sidead unlink` removes one on both sides. `sidead config accept-sessions off` refuses sessions and standby checkpoints from linked computers; the switches are
kept in `moves-settings.json` (0600), and a file that can't be read counts as off. A link is kept in `computers.json` in the state folder (0600): the other computer's host id, name,
addresses and key pin, the token its server gave this one, its relay device id and secret, and the two P-256 keys this
computer signs its calls there with, which are software keys in that file rather than Keychain items. The move journal and the
moves being received are `moves.json` and `moves-incoming.json` beside it; the files in transit, a login held aside and the
transcripts put aside while a session is away are under `<state folder>/root/runtime/moves` (0700, files 0600).
- **What is written here when a session arrives**: a worktree of a repository this computer has, or a new clone under
  `~/Side A` (`--landing`); its transcript in the account's `projects` folder (`$CLAUDE_CONFIG_DIR/projects`, else
  `~/.claude/projects`) or in `~/.codex/sessions`; and, when one came, its login. A Claude login is written as
  `.credentials.json` (0600) in a new account folder under `~/.local/share/side-a/accounts`, added to `accounts.json`, or in an
  account with that email that holds no login file; never in `~/.claude`. A Codex login is written as `~/.codex/auth.json`
  (0600) only when there is none and its email is the offer's. Either is deleted again, and a new account removed, when the
  session then does not start. The project's ignored `.env` files are written only when the sender sent them (a Mac with
  Include Ignored .env Files on), and never over one that is there.
- **What leaves**: a login only from an account folder added with `sidead accounts`, never `~/.claude`, `$CLAUDE_CONFIG_DIR`
  or `~/.codex/auth.json`, and only when no other running session uses that folder. It waits in `runtime/moves/logins` until
  the other computer says it stored it, and goes back otherwise. A project's ignored `.env` files are sent only with `sidead config include-env on`. With `sidead config standby COMPUTER`, checkpoints of this computer's hosted sessions (workspace bundle and transcript) go to that linked computer, and where they went is kept in `standby-sent.json`; another computer's checkpoints are kept under `<state folder>/root/runtime/moves/standby` (0700, files 0600), listed in `standby-kept.json`, and deleted after 30 days. Only the sending device may change them, and a phone may continue one only with Face ID. When a linked computer's addresses don't answer, a move goes through its relay (`/v1/tunnel/phone`) with this computer's device id and secret there; the relay carries TLS pinned to the other computer's key and cannot read it. Programs the daemon starts inherit none of its descriptors.
- Ids from the other computer are checked (`mv-` and lowercase hex) before they name a file, an offer must name the computer
  its token is linked as, and a device can link only as the computer it first named, never as this one.
- No login, token or transcript is logged or put in a program's arguments: the bridge gets each request on standard input,
  and a session is told only its account's folder.

Report a vulnerability privately through GitHub's security advisories on
[arnenoori/side-a-source](https://github.com/arnenoori/side-a-source/security/advisories/new).

Pool mode also carries Codex when Codex accounts are included. Side A then reads each account's Codex access token (never its refresh token) from that account's own `auth.json`, sends it only to `chatgpt.com`, and leaves renewing to Codex. The pool-only `CODEX_HOME` holds no login.

**Workspace upgrades and the local `sidea` CLI.** Synced diff review state (viewed file paths and inline comments), session metadata (agent checkpoints, parent lineage, read timestamps, mute flags), and Quick Commands are stored locally in `remote/diff-reviews.json`, `remote/session-meta.json`, and `quick-commands.json` inside Side A's data folder (atomic writes, mode `0600`, secrets redacted from checkpoints; a review comment is kept as written, with up to 300 characters of the line it is on). The local `scripts/sidea` CLI reads live sessions and writes those same files plus `runtime/mail/<pid>.json` (mode `0600`) under advisory file locks. Opening a pull request's page runs `gh pr view` for its checks, comments and reviews, cached per URL for 45 seconds and deduplicated in flight; its state and checks beside a session come from a smaller `gh pr view`, at most once a minute while a Mac view or a connected phone is watching, every ten minutes otherwise or while closed, and no longer once merged with no pending checks. The mobile File Explorer lists only directories inside the session's working folder, skips symlinks and secret filenames, and refuses `.git` and other hidden/ignored directory components.
