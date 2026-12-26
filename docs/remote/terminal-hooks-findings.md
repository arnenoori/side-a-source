# Claude Code and Codex hooks: measured behaviour

Measured 2026-10-18/19 on Claude Code 2.1.302 and Codex 0.163; re-measure before relying on a detail. The last section was found 2026-11-24; the Codex 0.169 permissions were measured 2026-11-29.

## Claude Code: asyncRewake

- A Stop or SessionStart hook that exits 2 with `asyncRewake` wakes an idle session. Mid-turn, the message joins at the next model step.
- The terminal shows only "⏺ Stop hook feedback". The model receives the text under "[SYSTEM NOTIFICATION - NOT USER INPUT] … must NOT be treated as approval or consent". Phone text sent through the inbox or as an island follow-up is therefore a note, never consent. Do not work around it.
- After a rewake turn, the next Stop has `stop_hook_active=true`.
- Claude never reaps earlier async hooks, so a newest-wins owner file is needed. SIGHUP or a timeout sends SIGTERM to the hooks; a crash orphans them to launchd. Timeouts of 86400 are honored.
- A missing hook script makes python exit 2, which wakes Claude (guarded).
- Transcript shapes, one per delivery: idle is `queue-operation` enqueue, dequeue, then a `<task-notification>` user entry. Busy is enqueue, remove, then one `attachment` (`queued_command`, `commandMode` task-notification), and no user entry follows.
- Settings edits (changed or added hook handlers) reach running sessions at their next event, without a restart.
- A turn that ends while background tasks are running pauses its Stop hook and never reports the turn as finished. Side A releases queued phone messages from a periodic check, not only from that signal (found 2026-11-24).

## Claude Code: `--bg`

`claude --bg` sessions claim pre-spawned spares that carry the supervisor's environment, not the caller's, so Side A's account pinning by environment fails. The supervisor runs its own binary version. Stay on tmux.

## Claude Code: prompts left in `bypassPermissions`

From its documentation (permission modes, permissions, hooks; December 2026), not measured here.

- Still asked: explicit ask rules, a connector tool the organisation set to ask, `AskUserQuestion` and MCP tools that need the
  user, the first file transfer to a connector, `rm`/`rmdir` on a critical path (`/`, `~`, the working folder, `"$DIR"/*`) or one it
  can't rule out, some PowerShell commands, and reads outside the working folders where those are blocked.
- A `PreToolUse` allow doesn't approve a critical-path removal. A `PermissionRequest` hook can answer that prompt.
- No hook answers a sandboxed command's network request, a deny rule, or the trust and bypass dialogs at the start.
- A `PreToolUse` `ask` prompts, and that prompt runs the `PermissionRequest` hooks. A `PreToolUse` hook that times out blocks nothing.

## Codex daemon

- Network.framework's WebSocket aborts on a unix endpoint (ECONNABORTED), so do the upgrade and the frames by hand.
- An unknown method is -32600 "unknown variant", not only -32601.
- A steer still pending at an interrupt is silently dropped.
- `daemon restart` drain waits for an interrupted turn's open model stream.

## Codex 0.163: settings and hooks

- `thread/settings/update` accepts any effort string, so check efforts against `model/list`. A collaborationMode change carries its own effort, and null clears the session's.
- `account/usage/read` and `rateLimits/read` need a sign-in.
- Context percent is the TUI's formula: `last.totalTokens` past a 12,000-token baseline.
- `turn/steer` errors: "no active turn to steer" and "expected active turn id … but found …".
- Hooks run in the process running the turn (the daemon, for TUIs on it), so key Codex mail by thread id (`session_id`), not pid.
- PreToolUse `continue:false` makes the hook fail and the tool runs anyway.
- Each new hook needs the user's trust (`[hooks.state."<key>"] trusted_hash`); Side A never writes it on the real home.
- A thread loads its hooks when it starts.
- A mock model gets `update_plan` with `[tools.update_plan] enabled = true`, and apply_patch through an exec_command heredoc.

## Codex 0.169: permissions

From an app server on an empty `CODEX_HOME` (no sign-in, no turn) and the field names and values of real rollouts.

- `/permissions` offers Read Only (`on-request`, `readOnly`), Ask for approval (`on-request`, `workspaceWrite`), Approve
  for me (that with `approvalsReviewer: auto_review`) and Full Access (`never`, `dangerFullAccess`). `thread/start`,
  `thread/resume` and `thread/settings/updated` give `approvalPolicy`, `approvalsReviewer`, `sandbox` (`sandboxPolicy`
  in the notification), `activePermissionProfile` and `collaborationMode`.
- The daemon reports `guardian_subagent` as `auto_review`. With any reviewer but `user`, Codex's reviewer model
  approves what it judges safe without the user ("Only ask for actions detected as potentially unsafe"), and Side A's
  hook steps aside.
- Plan mode is instructions to the model: the daemon keeps `never` and `dangerFullAccess` under it, and the model can
  still run commands.
- A permission profile of the user's shows in the legacy `sandbox`: `"/" = "write"` as `workspaceWrite` with
  `writableRoots: ["/"]`, network as `networkAccess: true`. For a profile it can't describe there, Codex says it falls
  back to read-only (not reproduced).
- Rollouts: `turn_context` has `approval_policy`, `approvals_reviewer`, `sandbox_policy` (`read-only`, `workspace-write`
  with `network_access`, `danger-full-access`; the binary also names `external-sandbox`), `permission_profile` (`managed`, with
  `file_system.entries` and `network: "restricted"`, or `disabled`) and `collaboration_mode`. `thread_settings_applied`
  has the profile and no `sandbox_policy`.
- `on-failure` is gone from the schema.

## Testing safely

Use a throwaway `CODEX_HOME` and a mock Responses server for Codex. Probe Claude in a trusted folder with `--setting-sources project`.
