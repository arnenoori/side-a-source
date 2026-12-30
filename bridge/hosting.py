"""Hosted sessions: Side A's own tmux server (`tmux -L sidea`), its config and the launcher every
start and attach goes through. See docs/remote/hosting.md."""
import os
from pathlib import Path
import re
import subprocess

import hostos
from hostos import atomic_write_text as write_private

SOCKET = "sidea"
MINIMUM = (3, 4)
CANDIDATES = hostos.tmux_candidates()
SYSTEM_TERMINFO = hostos.system_terminfo()

CONFIG = """\
# Written by Side A at launch; edits are overwritten. Your own ~/.tmux.conf is not read.
set -s  escape-time 0
set -s  exit-empty off
set -s  extended-keys on
set -s  extended-keys-format csi-u
set -s  focus-events on
set -s  set-clipboard on
set -s  default-terminal "tmux-256color"
set -su terminal-features
set -as terminal-features ",xterm-256color:RGB:extkeys:sync:title:clipboard:ccolour:cstyle"
set -as terminal-features ",xterm-ghostty:RGB:extkeys:sync:title:clipboard"
set -s  copy-command "pbcopy"

set -g  default-shell /bin/zsh
set -g  update-environment ""
set -g  history-limit 50000
set -g  status off
set -g  prefix None
set -g  prefix2 None
set -g  mouse on
# Mouse on for scrolling and selection, but no right-click menus: their items (kill, swap, respawn) act on a pane
# with one click, and a phone viewer's taps arrive as clicks.
unbind -q -n MouseDown3Pane
unbind -q -n M-MouseDown3Pane
unbind -q -n MouseDown3Status
unbind -q -n M-MouseDown3Status
unbind -q -n MouseDown3StatusLeft
unbind -q -n M-MouseDown3StatusLeft
unbind -q -n MouseDown3Empty
unbind -q -n M-MouseDown3Empty
# A wheel step moves the history five lines. With Option held it moves one, which a phone's finger needs to stay on its line.
bind -T copy-mode    M-WheelUpPane   send-keys -X scroll-up
bind -T copy-mode    M-WheelDownPane send-keys -X scroll-down
bind -T copy-mode-vi M-WheelUpPane   send-keys -X scroll-up
bind -T copy-mode-vi M-WheelDownPane send-keys -X scroll-down
set -g  destroy-unattached off
set -g  remain-on-exit on
set -g  remain-on-exit-format "Session ended (#{?pane_dead_status,status #{pane_dead_status},signal #{pane_dead_signal}})."
set -g  set-titles on
set -g  set-titles-string "#{pane_title}"
set -g  allow-passthrough off
set -g  allow-rename off
set -gw window-size latest
set -gw aggressive-resize off

# Hooks wake the app; indexes are fixed so re-sourcing replaces instead of appending.
set-hook -g pane-died[50]        "wait-for -S sidea-changed"
set-hook -g session-closed[50]   "wait-for -S sidea-changed"
set-hook -g session-created[50]  "wait-for -S sidea-changed"
set-hook -g client-attached[50]  "wait-for -S sidea-changed"
set-hook -g client-detached[50]  "wait-for -S sidea-changed"
set-hook -g client-active[50]    "wait-for -S sidea-changed"
set-hook -g client-resized[50]   "wait-for -S sidea-changed"
"""

# The arguments by which `claude` goes on with an earlier conversation, which may be another account's, as a zsh pattern.
EARLIER = "-c|-cp|-pc|-r|-pr|-r?*|--continue|--resume|--resume=*|--fork-session|--from-pr|--from-pr=*"

# zsh, not sh: ${(q)@} quotes arguments exactly and zsystem flock serializes starts.
LAUNCHER = r"""#!/bin/zsh -f
# Written by Side A at launch; edits are overwritten.
emulate -L zsh; setopt no_unset pipe_fail extended_glob
zmodload -F zsh/datetime p:EPOCHSECONDS; zmodload zsh/system
root=${0:A:h:h}
tmux=$(<$root/runtime/tmux-path) 2>/dev/null
[[ -n $tmux && -x $tmux ]] || { print -u2 "Side A found no tmux 3.4 or later."; exit 69; }
conf=$root/runtime/tmux.conf
# Always the default socket folder, as the app uses: a TMUX_TMPDIR exported in one shell would
# otherwise put that shell on another server. SIDE_A_TMUX_SOCKET (a path) is for tests. -u: without
# a UTF-8 locale tmux prints tabs and non-ASCII in formats as '_'.
if [[ -n ${SIDE_A_TMUX_SOCKET:-} ]]; then T=($tmux -u -S $SIDE_A_TMUX_SOCKET -f $conf); else T=($tmux -u -L sidea -f $conf); fi
unset TMUX TMUX_PANE TMUX_TMPDIR

# tmux ends a command at any argument ending in ';', even after --; '\;' is a literal ';'.
arg() { [[ ${1-} == *\; ]] && print -r -- "${1%;}\\;" || print -r -- "${1-}"; }

ensure_server() {
  $T show -s exit-empty >/dev/null 2>&1 && return
  env -i HOME=$HOME USER=${USER:-} LOGNAME=${LOGNAME:-} SHELL=/bin/zsh PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    LANG=${LANG:-en_US.UTF-8} TMPDIR=${TMPDIR:-/tmp} ${SSH_AUTH_SOCK:+SSH_AUTH_SOCK=$SSH_AUTH_SOCK} \
    $T start-server
}

project_of() {
  local common p
  common=$(git -C $1 rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && p=${${common%/.git}:t} || p=${1:t}
  p=${${(L)p}//[^a-z0-9]##/-}; p=${p[1,24]}; p=${${p#-}%-}
  print -r -- ${p:-session}
}

new_name() {
  local base=sa-$(project_of $1) name
  repeat 20; do
    name=$base-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')
    $T has-session -t "=$name" 2>/dev/null || { print -r -- $name; return; }
  done
  return 75
}

# A worktree for this session at <repo>/.sidea-worktrees/<name> on sidea/<name>, from BASE in the
# checkout cwd is in, keeping cwd's place inside it. Folder trust carries over from the repository
# (Claude Code 2.1.302, Codex 0.163). Gitignored .env files are copied and listed in copied.txt,
# so the app can say so and remove unchanged copies when the session ends.
make_worktree() {
  local common top f
  common=$(git -C $cwd rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || { print -u2 "Not in a git repository: $cwd"; return 1; }
  top=$(git -C $cwd rev-parse --show-toplevel) || return 1
  [[ ${common:t} == .git ]] || { print -u2 "Side A makes worktrees only for repositories with a .git folder."; return 1; }
  repo=${common:h} branch=sidea/$name tree=${common:h}/.sidea-worktrees/$name
  git -C $cwd -c core.fsmonitor=false worktree add --quiet --no-track -b $branch $tree $worktree >&2 || return 1
  # On a line of its own: a file that doesn't end in a newline would join it to the user's last pattern.
  if ! grep -qxF '/.sidea-worktrees/' $common/info/exclude 2>/dev/null; then
    mkdir -p -- $common/info
    [[ -s $common/info/exclude && -n $(tail -c 1 -- $common/info/exclude) ]] && print >> $common/info/exclude
    print -r -- '/.sidea-worktrees/' >> $common/info/exclude
  fi
  git -C $top -c core.fsmonitor=false ls-files --others --ignored --exclude-standard --directory -z 2>/dev/null | while IFS= read -r -d '' f; do
    [[ ${f:t} == .env* && $f != */ && -f $top/$f ]] || continue
    # The commit the worktree is cut from may not ignore it yet: `git add -A` there would then commit the keys.
    git -C $tree -c core.fsmonitor=false check-ignore -q -- ./$f </dev/null || { print -u2 -r -- "Not copied, because this commit doesn't ignore it: $f"; continue; }
    mkdir -p -- ${tree}/${f:h} && cp -p -- $top/$f $tree/$f && print -r -- $f >> $dir/copied.txt
  done
  [[ -s $dir/copied.txt ]] && print -r -- $top > $dir/copied-from
  # git reports resolved paths (/private/tmp, not /tmp).
  local here=${cwd:A}
  # An ignored or untracked folder isn't in the worktree.
  [[ $here == $top(|/*) && -d $tree${here#$top} ]] && cwd=$tree${here#$top} || cwd=$tree
}

finish() {
  print -r -- $1
  (( detach )) || exec $T attach-session -t "=$1"
}

# host <claude|codex|antigravity> [--detach] [--cwd DIR] [--pin NAME] [--origin X] [--session ID] [--key K]
#      [--command PATH] [--env NAME=VALUE]... [--worktree BASE] [--prompt-file F] -- ARGS...
host() {
  local agent=${1:-}; shift
  local executable=$agent prompt_flag=-- launch_prefix=
  local detach=0 command= cwd=$PWD pin= origin=terminal session= promptfile= key= name= existing= lock worktree= repo= tree= branch=
  local -a envs
  while (( $# )); do
    case $1 in
      (--detach) detach=1;; (--cwd) cwd=$2; shift;; (--pin) pin=$2; shift;;
      (--origin) origin=$2; shift;; (--session) session=$2; shift;; (--prompt-file) promptfile=$2; shift;;
      (--command) command=$2; shift;;
      (--key) key=$2; shift;; (--env) envs+=(-e "$(arg "$2")"); shift;; (--worktree) worktree=$2; shift;;
      (--) shift; break;; (*) break;;
    esac; shift
  done
  [[ $agent == (claude|codex|antigravity) ]] || { print -u2 "usage: sidea-tmux host claude|codex|antigravity [options] -- ARGS"; return 64; }
  if [[ $agent == antigravity ]]; then
    executable=$(<$root/runtime/agy-path) 2>/dev/null
    [[ -n $executable && -x $executable ]] || { print -u2 "Side A found no Antigravity CLI (agy)."; return 69; }
    local flag
    for flag in "$@"; do
      case $flag in
        (--fork|--fork=*|--fork-session|--image|--image=*|--images|-I)
          print -u2 "Antigravity hosting does not support forks or image attachments."; return 64;;
      esac
    done
    prompt_flag=-i
    # Keep normal shell startup. The account's private HOME and auth settings apply to agy.
    launch_prefix='if [[ -n ${SIDE_A_AGY_HOME:-} ]]; then
      unset GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_APPLICATION_CREDENTIALS AGY_ADC_AUTH GOOGLE_GEMINI_BASE_URL AGY_ACP_CCPA_PROJECT
    fi
    HOME="${SIDE_A_AGY_HOME:-$HOME}" '
  fi
  [[ -n $command ]] && executable=$command
  [[ -d $cwd ]] || { print -u2 "No such folder: $cwd"; return 66; }
  ensure_server || return 69
  mkdir -p -m 700 $root/runtime/hosted && : >> $root/runtime/hosted/.lock
  # One start at a time, so a retried start or a second resume finds the first instead of racing it.
  zsystem flock -t 30 -f lock $root/runtime/hosted/.lock || return 75
  if [[ -n $key ]]; then
    for existing in $root/runtime/hosted/*/key(N); do
      [[ $(<$existing) == $key ]] && { zsystem flock -u $lock; [[ -n $promptfile ]] && rm -f -- $promptfile; finish ${existing:h:t}; return; }
    done
  fi
  if [[ -n $session ]]; then
    existing=$($T list-panes -a -F "#{pane_dead}	#{@sidea_session}	#{session_name}" 2>/dev/null | awk -F '\t' -v s="$session" '$1 == 0 && $2 == s { print $3; exit }')
    [[ -n $existing ]] && { zsystem flock -u $lock; [[ -n $promptfile ]] && rm -f -- $promptfile; finish $existing; return; }
  fi
  name=$(new_name $cwd) || { zsystem flock -u $lock; return 75; }
  local dir=$root/runtime/hosted/$name; mkdir -p -m 700 $dir
  if [[ -n $worktree ]]; then
    make_worktree || { zsystem flock -u $lock; rm -rf -- $dir; return 65; }
  fi
  [[ -n $key ]] && print -r -- $key > $dir/key
  [[ -n $promptfile ]] && mv -f -- $promptfile $dir/prompt.txt
  {
    print -r -- "cd -- ${(q)cwd} || exit 66"
    if [[ $agent == claude ]]; then
      # An earlier conversation, resumed here, may be another account's: Claude Code still asks about it.
      local word earlier=
      for word in "$@"; do [[ $word == (@EARLIER@) ]] && earlier=-c; done
      # Without the shell line, Claude Code's account dialog is turned off here by the same rules (shell_snippet),
      # and an account the session was started on is used all the same.
      print -r -- "if (( \$+functions[_side_a_select] )); then _side_a_select claude claude 'claude $earlier'; elif [[ -n \"\${SIDE_A_PIN:-}\" ]]; then"
      print -r -- "  [[ -f ${(q)root}/runtime/accounts/\$SIDE_A_PIN ]] && export CLAUDE_SECURESTORAGE_CONFIG_DIR=\"\$(<${(q)root}/runtime/accounts/\$SIDE_A_PIN)\""
      print -r -- "elif [[ -z '$earlier' && "'-z "${ANTHROPIC_BASE_URL:-}${ANTHROPIC_AUTH_TOKEN:-}" && -z "${CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG+x}" ]]; then'
      print -r -- "  [[ -f ${(q)root}/runtime/continue-accounts ]] && read -r _side_a_app < ${(q)root}/runtime/continue-accounts && kill -0 \"\$_side_a_app\" 2>/dev/null && export CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1"
      print -r -- 'fi'
    else
      print -r -- '(( $+functions[_side_a_select] )) && _side_a_select'
    fi
    if [[ -f $dir/prompt.txt ]]; then
      print -r -- "_side_a_prompt=\$(<${(q)dir}/prompt.txt); rm -f -- ${(q)dir}/prompt.txt"
      print -r -- "$launch_prefix${(q)executable} ${(j: :)${(q)@}} $prompt_flag \"\$_side_a_prompt\""
    else
      print -r -- "$launch_prefix${(q)executable} ${(j: :)${(q)@}}"
    fi
  } > $dir/launch.zsh
  # User arguments travel in launch.zsh; the pane's argv holds only fixed words. The options are
  # set in the same invocation, so nothing can see the session without them.
  # The folder isn't given with -c: tmux reads that as a format, and a folder named `#(command)` would run the command
  # before Claude Code asks whether to trust it. Without -c the pane starts in the folder tmux was called from.
  (cd -q -- $cwd && $T new-session -d -s $name -x 120 -y 40 -e SIDE_A_HOSTED=$name \
       ${pin:+-e} ${pin:+"$(arg "SIDE_A_PIN=$pin")"} $envs \
       -- /bin/zsh -lic 'source "$1"' zsh $dir/launch.zsh \; \
     set -t "=$name:" @sidea_v 1 \; set -t "=$name:" @sidea_agent $agent \; set -t "=$name:" @sidea_cwd "$(arg "$cwd")" \
     \; set -t "=$name:" @sidea_origin "$(arg "$origin")" \; set -t "=$name:" @sidea_session "$(arg "$session")" \
     \; set -t "=$name:" @sidea_account "$(arg "$pin")" \; set -t "=$name:" @sidea_key "$(arg "$key")" \
     \; set -t "=$name:" @sidea_repo "$(arg "$repo")" \; set -t "=$name:" @sidea_worktree "$(arg "$tree")" \
     \; set -t "=$name:" @sidea_branch "$(arg "$branch")" \
     \; set -t "=$name:" @sidea_created $EPOCHSECONDS \; set -F -t "=$name:" @sidea_pane '#{pane_id}') \
     || { zsystem flock -u $lock; rm -rf -- $dir; return 70; }
  zsystem flock -u $lock
  finish $name
}

# One request to the running app on its socket (Sources/SideA/ShellControl.swift): "attach NAME@COMPUTER" or "list".
# The reply's lines land in the caller's $answer: "ok" first, with a terminal's folder after it for an attach, or
# "no" and the sentence to show. Only the app's own user can reach the socket; it never answers with a secret.
ask_app() {
  local sock=$root/runtime/cli/app.sock fd line
  answer=()
  [[ $* != *$'\n'* ]] || { print -u2 "A name can't have a line break in it."; return 64; }
  zmodload zsh/net/socket 2>/dev/null && [[ -S $sock ]] && zsocket $sock 2>/dev/null || { print -u2 "Side A isn't running. Open it, then try again."; return 69; }
  fd=$REPLY
  print -r -u $fd -- "$*"
  while IFS= read -r -t 30 -u $fd line; do answer+=("$line"); done
  exec {fd}>&-
  (( $#answer )) || { print -u2 "Side A didn't answer."; return 69; }
  [[ $answer[1] == ok || $answer[1] == "ok "* ]] && return 0
  print -u2 -r -- "${answer[1]#no }"; return 1
}

attach() {
  local -a answer
  # A session on a linked computer: the app opens the way there, and this terminal joins it as the app's own tabs do.
  if [[ ${1:-} == *@* ]]; then
    ask_app attach "$1" || return
    exec $root/runtime/sidea-remote "${answer[1]#ok }"
  fi
  ensure_server || return 69
  if [[ -n ${1:-} ]]; then exec $T attach-session -t "=$1"; fi
  local -a here=(${(f)"$($T list-sessions -F '#{@sidea_cwd}	#{session_name}' 2>/dev/null | awk -F '\t' -v d="$PWD" '$1 == d { print $2 }')"})
  if (( $#here == 1 )); then exec $T attach-session -t "=$here[1]"; fi
  list
  (( $#here > 1 )) && print "Several sessions run here; name one: sidea attach <name>"
  return 0
}

# ls [--all]: the sessions hosted here, and with --all the linked computers' too, as NAME@COMPUTER.
list() {
  local out=$($T list-sessions -F '#{session_name}  #{@sidea_agent}  #{@sidea_cwd}' 2>/dev/null) line failed=0
  local -a answer lines=(${(f)out})
  if [[ ${1:-} == --all ]]; then
    ask_app list || failed=$?
    for line in ${answer[2,-1]}; do
      if [[ $line == '! '* ]]; then print -u2 -r -- ${line#! }; else lines+=("$line"); fi
    done
  fi
  if (( $#lines )); then print -r -l -- $lines; else print "No hosted sessions."; fi
  return $failed
}

cmd=${1:-}; shift 2>/dev/null
case $cmd in
  (host) host "$@";; (attach) attach "$@";; (ls) list "$@";;
  # The server up and nothing else, so the first session of the day doesn't wait for it.
  (warm) ensure_server;;
  (*) print -u2 "usage: sidea-tmux host|attach|ls|warm"; exit 64;;
esac
""".replace("@EARLIER@", EARLIER)


def runtime(root):
    return Path(root) / "runtime"


def version(binary):
    """(major, minor) from `tmux -V` ("tmux 3.7c", "tmux next-3.8"), or None."""
    try:
        output = subprocess.run([binary, "-V"], capture_output=True, text=True, timeout=5, check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    found = re.search(r"(\d+)\.(\d+)", output)
    return (int(found[1]), int(found[2])) if found else None


def find_tmux(bundled=None):
    """The one tmux every client runs: the app's own build (Contents/Helpers/tmux, see
    scripts/build-tmux.sh) if it ships one, else Homebrew's or MacPorts' in development builds."""
    for path in ([bundled] if bundled else []) + CANDIDATES:
        if path and os.access(path, os.X_OK) and (version(path) or (0, 0)) >= MINIMUM:
            return path
    return None


def tmux_path(root):
    try:
        path = (runtime(root) / "tmux-path").read_text().strip()
    except OSError:
        return None
    return path if path and os.access(path, os.X_OK) else None


def adapted(text):
    """CONFIG for a host that isn't a Mac: its own shell, and no `pbcopy`. A Mac's text is returned as it is."""
    if hostos.DARWIN:
        return text
    lines = [line for line in text.splitlines(keepends=True) if "copy-command" not in line]
    return "".join(f"set -g  default-shell {hostos.login_shell()}\n" if "default-shell" in line else line for line in lines)


def config(terminfo=None):
    """CONFIG for this Mac. Panes are tmux-256color, described by the app's own terminfo when it
    ships one (Contents/Resources/terminfo) or by the system's; with neither, screen-256color,
    which every macOS has."""
    entry = "74/tmux-256color"
    if terminfo and "'" not in str(terminfo) and (Path(terminfo) / entry).is_file():
        # The trailing colon keeps the system's own entries for every other terminal.
        return adapted(CONFIG) + f"set-environment -g TERMINFO_DIRS '{terminfo}:'\n"
    if any((Path(folder) / entry).is_file() for folder in SYSTEM_TERMINFO):
        return adapted(CONFIG)
    return adapted(CONFIG).replace('default-terminal "tmux-256color"', 'default-terminal "screen-256color"')


def install(root, bundled=None):
    folder = runtime(root)
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    (folder / "hosted").mkdir(exist_ok=True, mode=0o700)
    binary = find_tmux(bundled)
    terminfo = Path(binary).parent.parent / "Resources/terminfo" if binary and binary == bundled else None
    write_private(folder / "tmux.conf", config(terminfo))
    if hostos.has_launcher():
        from antigravity_bridge import find_agy

        write_private(folder / "sidea-tmux", LAUNCHER, 0o700)
        agy = find_agy()
        if agy:
            write_private(folder / "agy-path", agy + "\n")
        else:
            (folder / "agy-path").unlink(missing_ok=True)
    if not binary:
        (folder / "tmux-path").unlink(missing_ok=True)
        return {"tmux": None, "running": False}
    write_private(folder / "tmux-path", binary + "\n")
    command, env = server(binary)
    try:
        running = subprocess.run(command + ["source-file", str(folder / "tmux.conf")],
                                 capture_output=True, timeout=5, env=env, check=False).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        running = False
    return {"tmux": binary, "version": ".".join(map(str, version(binary) or ())), "running": running}


def server(binary):
    socket = os.environ.get("SIDE_A_TMUX_SOCKET")
    env = {k: v for k, v in os.environ.items() if k not in ("TMUX", "TMUX_TMPDIR")}
    # -u: without a UTF-8 locale tmux prints tabs and non-ASCII in formats as '_'.
    return [binary, "-u"] + (["-S", socket] if socket else ["-L", SOCKET]), env


def panes(root):
    binary = tmux_path(root)
    if not binary:
        return {}
    command, env = server(binary)
    try:
        output = subprocess.run(command + ["list-panes", "-a", "-F", "#{pane_pid}\t#{pane_dead}\t#{session_name}"],
                                capture_output=True, text=True, timeout=1, env=env, check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return {}
    found = {}
    for line in output.splitlines():
        parts = line.split("\t")
        if len(parts) == 3 and parts[0].isdigit() and parts[1] == "0":
            found[int(parts[0])] = parts[2]
    return found


def hosted_by(pid, parents, panes, steps=32):
    for step in range(steps):
        if pid in panes:
            return panes[pid], step
        pid = parents.get(pid, 1)
        if pid <= 1:
            return None
    return None


def match(sessions, parents, panes):
    best = {}
    for row in sessions:
        found = hosted_by(row["pid"], parents, panes)
        row["hosted"] = None
        if found and (found[0] not in best or found[1] < best[found[0]][1]):
            best[found[0]] = (row, found[1])
    for name, (row, _) in best.items():
        row["hosted"] = name
    return sessions
