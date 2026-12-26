# Inside the Linux daemon

How the parts of `sidead` work and which code they share with the Mac. The rules are in `Daemon/AGENTS.md`; what a user
sees is in `docs/ports/linux.md`.

## Sessions

Sessions (`SessionServices`, `HostedTmux`, `SessionBridge`) run the Mac's Python bridge (`bridge/`, found beside the binary at `share/side-a/bridge` or in a checkout) and a tmux on Side A's own socket. Start programs with `Run.process` (lint refuses Foundation's `Process` without a reason). It closes every descriptor but stdin, stdout and stderr in the child (`addclosefrom_np` on Linux, `POSIX_SPAWN_CLOEXEC_DEFAULT` on Darwin): NIO sets no close-on-exec, and a tmux server that kept the listener held the port after the daemon stopped. What needs a hook the daemon doesn't run is not offered; add a capability only with the route that serves it.

## Permission requests

Permission requests (`Approvals`, `HookSocket`, `Hooks`, `RelayLink+Requests`) reuse the Mac's `bridge/island_hook.py` and `SideACore`'s `IslandRequest`, `RemoteAnswers`, `AllowGate` and `IslandAnswer`: put a rule there, not here. `sidead hooks` is the only thing in the daemon that edits a user's file (`settings.json`, through the bridge's `island on --permission-only --claude-dir`), so keep it explicit, marked and removable, and keep the hook failing open. The stand-in agent is `Tests/Fixtures/fake-claude-permission.py`.

## Accounts

Accounts (`Accounts.swift`) are folders run with `CLAUDE_CONFIG_DIR`; the usage read-out never refreshes a login, and nothing in the daemon signs in. How long the endpoint is left alone after a refusal follows the Mac's `AccountStore`: it answers 429 to a login read every minute or two. An expired access token is an idle account, not an ended login. A snapshot never waits for the network; readings follow as `usage.update`. A `.credentials.json` or Codex `auth.json` is moved only with a moved session (`Moves+Logins.swift`), never from or into `~/.claude` or over an existing one. `bridge/hostos.py` `claude_dirs()` is how the bridge sees every account's sessions.

## Moving sessions

Moves (`Moves*.swift`, `MoveServices`, `MovePeer`, `PeerClient`, `Computers`) port the Mac's `Moves`: the order of events is `SideACore`'s `MoveJournal` and the files are `bridge/move.py`'s, so change a rule there and on the Mac first, then here. Ids from another computer go through `wellFormed` (`mv-`, `sb-` for a checkpoint, and the conversation) before they name anything. Tests run two daemons with separate homes, state and tmux sockets (the `MoveTests` suite in `MovesAndStandbyProofTests.swift` and its extensions, so they stay serialized). Standby is `Moves+Standby.swift`, both roles; the Mac's switches are `MoveSettings` (`sidead config`), read from disk each time, and an unreadable file turns everything off. Where this differs from the Mac on purpose (Run Here refuses when the other computer says it runs there; a copy is refused without a login; Accept Sessions' second sentence names `sidead config`), `docs/ports/linux.md` says so.

## Relay

The relay (`RelayHTTP`, `RelayTunnel`, `RelayLink`) is the Mac's protocol on NIO. Everything in `RelayTunnel` runs on its one event loop. `SIDEAD_TUNNEL_TRACE=1` logs every frame to stderr. `PeerTunnel` is the other end, the phone's role, for a move to a linked computer whose addresses don't answer: one WebSocket per linked computer, each request a stream spliced to a socket pair the pinned TLS runs on. Both ends share `TunnelSplice` (the credit window); change flow control there, once. The tests' `StubRelay` serves both ends and checks the device credential against the device list the Mac side sent.
