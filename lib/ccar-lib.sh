#!/usr/bin/env bash
# Shared helpers for the claude-autoresume commands. Sourced, never executed;
# expects $here to point at the repo root and, for everything but
# is_passthrough, config.sh to be sourced.

# The operator's own file mask. prepare_state_dirs narrows this process's, and what
# claude creates must not inherit that.
launch_umask="$(umask)"

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/ccar-freeze.sh"   # freeze_launch_prefix

# Whether an invocation must behave exactly like the native CLI instead of being
# wrapped: only an interactive session launch belongs in tmux.
is_passthrough() {
  [ -t 0 ] && [ -t 1 ] || return 0     # a pipe on either end -> headless/scripted
  local a
  for a in "$@"; do
    case "$a" in
      --) break ;;
      -p|--print|-h|--help|-v|--version|--bg|--background) return 0 ;;
    esac
  done
  for a in "$@"; do
    case "$a" in
      --) return 1 ;;                  # what follows is a prompt -> wrap
      -*) ;;
      agents|attach|auth|auto-mode|doctor|gateway|import|install|logs|mcp|plugin|plugins|project|purge|respawn|rm|setup-token|stop|kill|ultrareview|update|upgrade)
          return 0 ;;
      *)  return 1 ;;                  # first positional = a prompt -> wrap
    esac
  done
  return 1                             # bare `claude` -> wrap
}

# Pane registry: one file per Claude pane, read by the monitor. Tab-separated
# fields <socket_path>\t<session>\t<pane_id>\t<dir>; atomic write, 0600. Keyed by
# socket+pane (pane ids are only unique within a server).
register_pane() {  # $1=socket_path $2=session $3=pane_id $4=dir
  local key tmp
  key="$(printf '%s:%s' "$1" "$3" | tr -c 'A-Za-z0-9._-' '_')"
  tmp="$CCAR_PANES_DIR/.$key.$$"
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$CCAR_PANES_DIR/$key"
}

# True only when $1 is a live process that is actually our monitor. A bare
# `kill -0` cannot tell the monitor from whatever the OS later handed the same
# pid to: a reboot reassigns the dead monitor's pid to an unrelated process (seen
# in the wild: a `claude` pane), and the stale pidfile then wedges start_monitor
# into "already running" forever, so the glyphs never repaint. The script path is
# always an argv element whatever interpreter prefix bash adds, so match on it.
monitor_alive() {  # $1 = pid
  local pid="$1"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 1
  case "$(tr '\0' ' ' </proc/"$pid"/cmdline 2>/dev/null)" in
    *monitor.sh*) return 0 ;;
    *) return 1 ;;
  esac
}

# Start the account-wide monitor if not already running. The lock spans the check
# and the pidfile write: two launches at once would otherwise each start a
# monitor, and each would type its own resume. It is held until the new process has
# exec'd, since before that it still looks like the launcher. A cancel left behind while no
# monitor was running is dropped, or the new one would consume it and exit.
start_monitor() {
  local pidfile="$CCAR_STATE_DIR/monitor.pid" pid="" lock _
  exec {lock}>"$CCAR_STATE_DIR/monitor.lock"
  flock -w 5 "$lock" || true
  if [ -f "$pidfile" ]; then read -r pid <"$pidfile" || true; fi
  if monitor_alive "$pid"; then
    echo "Monitor already running (pid $pid)."
  else
    rm -f "$CCAR_STATE_DIR/cancel"
    CCAR_CONFIG="${CCAR_CONFIG:-$here/config.sh}" nohup bash "$here/bin/monitor.sh" >/dev/null 2>&1 {lock}>&- &
    pid=$!
    echo "$pid" >"$pidfile"
    for _ in {1..100}; do
      [[ "$(tr '\0' ' ' 2>/dev/null </proc/"$pid"/cmdline)" = "bash $here/bin/monitor.sh "* ]] && break
      sleep 0.02
    done
    echo "Monitor started (pid $pid). Log: $CCAR_LOG"
  fi
  exec {lock}>&-
}

# Registry rows for panes on a socket whose server is gone. Their pane ids get
# handed out again by the next session on that socket, so a row left behind would
# point the monitor at a pane it does not own.
forget_dead_panes() {
  local f socket
  find "$CCAR_PANES_DIR" -maxdepth 1 -type f -print0 2>/dev/null |
    while IFS= read -r -d '' f; do
      IFS=$'\t' read -r socket _ <"$f" || continue
      # An `if`, not `[ … ] && rm`: under `set -e` the &&-list returns non-zero on
      # the last loop iteration whenever that row is NOT ours, and with pipefail
      # that sinks the whole pipeline, failing every caller (rebuild_session,
      # cc-run's fresh path) whenever a foreign row happens to sort last.
      if [ "$(basename -- "$socket")" = "$CCAR_TMUX_SOCKET" ]; then rm -f "$f"; fi
    done
}

# Registry rows on server $1 whose pane has closed. tmux hooks run this the
# moment a pane exits or a window closes, so the record reopen reads never waits
# on the monitor's next poll. A server that cannot be listed is left alone: a
# reboot looks the same, and its rows are exactly what reopen needs.
forget_closed_panes() { # $1 = socket path
  local live f socket pane
  live="$(tmux -S "$1" list-panes -a -F '#{pane_id}' 2>/dev/null)" || return 0
  live="|${live//$'\n'/|}|"
  for f in "$CCAR_PANES_DIR"/*; do
    [ -e "$f" ] || continue
    IFS=$'\t' read -r socket _ pane _ <"$f" || continue
    [ "$socket" = "$1" ] || continue
    case "$live" in *"|$pane|"*) ;; *) rm -f "$f" ;; esac
  done
}

# Whether an invocation can be satisfied by a window this directory already has
# open. A bare `claude` and `claude -c` both mean "take me back to it"; a prompt
# to deliver, a session picker, or any other option is asking for something the
# running window cannot give.
wants_rejoin() { # $@ = the launcher's own arguments
  local a
  for a in "$@"; do
    case "$a" in
      -c|--continue) ;;
      *) return 1 ;;
    esac
  done
  return 0
}

# What the monitor's @ccar_busy says a pane is doing, in words (see config.sh).
busy_label() { # $1 = @ccar_busy
  case "$1" in
    1)     printf 'working' ;;
    bg)    printf 'idle, background work still running' ;;
    ask)   printf 'waiting for your answer' ;;
    limit) printf 'parked at the rate limit' ;;
    *)     printf 'idle' ;;
  esac
}

# --- reconstruction: reopen the Claude tabs of a server that is gone ----------
# The pane registry is the record of what was open. The monitor's
# registry_panerefs() drops a row the instant its pane dies, so while anything is
# running the registry tracks the live set; when the server dies WITH the monitor
# (reboot, wsl --shutdown, a crash) it freezes at exactly the set that was open.
# That is what we reopen — and because rows are written for every server a Claude
# pane ran on, not just the ccar fallback, this brings back tabs from the
# operator's own tmux too (a conversation is keyed by its directory, so the tmux
# server it used to live in does not matter).

# Whether socket+pane still exists on a REACHABLE server. A dead server's socket
# just yields nothing, so its rows read as not-live — the ones we reopen.
pane_is_live() { # $1 = socket path, $2 = pane id
  tmux -S "$1" list-panes -a -F '#{pane_id}' 2>/dev/null | grep -qxF "$2"
}

# Claude Code files a conversation under a slug of its directory, every character
# outside [A-Za-z0-9-] folded to a dash. No transcript there means `claude -c`
# would fail, so such a window opens a fresh conversation instead.
transcript_count() { # $1 = dir; echoes how many .jsonl transcripts that dir has
  local slug
  slug="$(printf '%s' "$1" | tr -c 'A-Za-z0-9-' '-')"
  set -- "$HOME/.claude/projects/$slug"/*.jsonl
  if [ -e "$1" ]; then printf '%s' "$#"; else printf '0'; fi
}

# Directories to reopen, one per line: every registry row whose pane is NOT still
# live somewhere (so we never duplicate a tab a surviving server still shows),
# whose directory still exists, deduped to one window each. Ordered by pane
# number, which tmux hands out in sequence, so windows come back roughly in the
# order they were opened (read as a number: a lexical sort puts %10 before %2).
# Registry-file mtime can't do this — /tmp here has second-granularity mtimes, so
# tabs opened in the same second would order arbitrarily.
reconstruct_candidates() {
  local f socket session pane dir
  [ -d "$CCAR_PANES_DIR" ] || return 0
  for f in "$CCAR_PANES_DIR"/*; do
    [ -e "$f" ] || continue
    IFS=$'\t' read -r socket session pane dir <"$f" || continue
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    pane_is_live "$socket" "$pane" && continue
    printf '%s\t%s\n' "${pane#%}" "$dir"
  done | sort -n -k1,1 | awk -F'\t' '!seen[$2]++ { print $2 }'
}

# --- interactive pick-list ---------------------------------------------------
# One selection state transition, kept pure so it is testable with no terminal.
# State is a cursor index and a string of one 0/1 flag per item ("selected").
# Echoes the next state and an action: "<cursor> <sel> none|confirm|cancel".
tui_apply_key() { # $1=n $2=cursor $3=sel $4=key
  local n="$1" cur="$2" sel="$3" key="$4" action=none i out=""
  case "$key" in
    up)     cur=$(( (cur - 1 + n) % n )) ;;
    down)   cur=$(( (cur + 1) % n )) ;;
    toggle) for ((i = 0; i < n; i++)); do
              if [ "$i" -eq "$cur" ]; then
                [ "${sel:$i:1}" = 1 ] && out+="0" || out+="1"
              else out+="${sel:$i:1}"; fi
            done; sel="$out" ;;
    all)    sel=""; for ((i = 0; i < n; i++)); do sel+="1"; done ;;
    none)   sel=""; for ((i = 0; i < n; i++)); do sel+="0"; done ;;
    confirm) action=confirm ;;
    cancel)  action=cancel ;;
  esac
  printf '%s %s %s' "$cur" "$sel" "$action"
}

# Read one keypress from fd 3 and map it to a tui_apply_key token. Arrow keys
# arrive as a 3-byte escape sequence (ESC [ A/B); we read the tail only after
# seeing ESC-[ so a lone ESC still reads as cancel.
_tui_readkey() {
  local a b c
  IFS= read -rsn1 a <&3 || { printf 'cancel'; return; }
  case "$a" in
    $'\x1b') IFS= read -rsn1 -t 0.05 b <&3
             if [ "$b" = '[' ]; then
               IFS= read -rsn1 -t 0.05 c <&3
               case "$c" in A) printf 'up' ;; B) printf 'down' ;; *) printf 'none' ;; esac
             else printf 'cancel'; fi ;;
    ' ')        printf 'toggle' ;;
    k|K)        printf 'up' ;;
    j|J)        printf 'down' ;;
    a|A)        printf 'all' ;;
    n|N)        printf 'none' ;;
    q|Q)        printf 'cancel' ;;
    ''|$'\r'|$'\n') printf 'confirm' ;;  # Enter: CR in raw mode, empty when read hits the newline delimiter
    *)          printf 'none' ;;
  esac
}

# Draw the list on the terminal (fd 3). After the first frame it rewinds the
# cursor over its own output so each redraw lands in place.
_tui_render() { # $1=n $2=cursor $3=sel $4=drawn-before(0/1); items in $tui_items
  local n="$1" cur="$2" sel="$3" drawn="$4" i mark point
  [ "$drawn" = 1 ] && printf '\033[%dA' "$((n + 2))" >&3
  printf '\r\033[K  \033[1mReopen which sessions?\033[0m  ↑↓ move · space toggle · a all · n none · enter go · q cancel\n' >&3
  for ((i = 0; i < n; i++)); do
    [ "${sel:$i:1}" = 1 ] && mark='[\033[32mx\033[0m]' || mark='[ ]'
    [ "$i" -eq "$cur" ] && point='\033[1m›\033[0m' || point=' '
    printf '\r\033[K %b %b %s\n' "$point" "$mark" "${tui_items[$i]}" >&3
  done
  printf '\r\033[K\n' >&3
}

# Interactive multi-select. Items arrive one per line on stdin; the chosen ones
# are printed one per line on stdout; return 1 if the user cancels. All items
# start selected. With no controlling terminal (a pipe, cc-attach -y) it cannot
# prompt, so it selects everything and returns 0. The body is a subshell so that its
# exit trap can put the terminal back, on Ctrl-C too.
tui_multiselect() (
  local -a tui_items=(); local line n cur=0 sel="" i tok action drawn=0 saved
  while IFS= read -r line; do tui_items+=("$line"); done
  n=${#tui_items[@]}
  [ "$n" -gt 0 ] || exit 1
  for ((i = 0; i < n; i++)); do sel+="1"; done
  if ! { exec 3<>/dev/tty; } 2>/dev/null; then
    printf '%s\n' "${tui_items[@]}"; exit 0
  fi
  saved="$(stty -g <&3 2>/dev/null)"
  trap 'printf "\033[?25h" >&3; stty "$saved" <&3 2>/dev/null' EXIT
  stty -echo -icanon <&3 2>/dev/null
  printf '\033[?25l' >&3   # hide cursor
  _tui_render "$n" "$cur" "$sel" "$drawn"; drawn=1
  while :; do
    tok="$(_tui_readkey)"
    read -r cur sel action <<<"$(tui_apply_key "$n" "$cur" "$sel" "$tok")"
    _tui_render "$n" "$cur" "$sel" "$drawn"
    case "$action" in confirm|cancel) break ;; esac
  done
  [ "$action" = cancel ] && exit 1
  for ((i = 0; i < n; i++)); do [ "${sel:$i:1}" = 1 ] && printf '%s\n' "${tui_items[$i]}"; done
  exit 0   # not the loop's status, which is 1 when the last row is unticked
)

# Directory of the Claude Code Mod, when this checkout contains the plugin.
# Interactive launches pass it as --plugin-dir so the plugin can take over
# limit handling. No plugin.json: callers launch claude unchanged.
mod_plugin_dir() {
  [ -f "$here/mod/.claude-plugin/plugin.json" ] || return 1
  printf '%s' "$here/mod"
}

# The command an interactive launch runs: claude in its own freezable scope (when
# freezing is on), with the mod loaded.
claude_argv() { # $1 = array varname to fill, $2... = claude's own arguments
  local -n _argv="$1"; shift
  local -a _scope=()
  local _mod
  freeze_launch_prefix _scope
  _argv=("${_scope[@]}" claude)
  if _mod="$(mod_plugin_dir)"; then _argv+=(--plugin-dir "$_mod"); fi
  _argv+=("$@")
}

# The same command as a line to type into a new window's shell. `exec`, so the
# window closes with claude. That shell has the tmux server's environment and file
# mask, not ours, so the line sets the mask, and a scope launch carries the
# user-manager address it was checked against.
claude_shell_line() { # $@ = claude's own arguments
  local -a argv=()
  claude_argv argv "$@"
  printf 'umask %s; ' "$launch_umask"
  [ "${argv[0]}" = claude ] || printf 'XDG_RUNTIME_DIR=%q ' "$XDG_RUNTIME_DIR"
  printf 'exec'
  printf ' %q' "${argv[@]}"
}

# Hooks on the target server: re-pack the status bar (bin/cc-status-rows) on
# every event that can change the window list's size, and drop a closed pane's
# registry row (bin/cc-forget-closed) as it closes. Indexes 47 and 48 rather than
# a plain set-hook, which writes index 0 and would replace an operator's own hook
# on the same event.
install_server_hooks() { # $1 = tmux command for the target server (tx, tmux)
  local rows forget ev
  rows="$(printf '%q' "$here/bin/cc-status-rows") '#{socket_path}'"
  forget="$(printf '%q' "$here/bin/cc-forget-closed") '#{socket_path}'"
  for ev in window-linked window-unlinked window-renamed client-attached client-resized client-session-changed; do
    "$1" set-hook -g "${ev}[47]" "run-shell -b \"$rows\""
  done
  for ev in pane-exited after-kill-pane window-unlinked session-closed; do
    "$1" set-hook -g "${ev}[48]" "run-shell -b \"$forget\""
  done
  "$1" run-shell -b "$rows"
}

# The cancel key, the hooks and the monitor: what any server hosting a watched
# pane needs.
watch_server() { # $1 = tmux command for the target server (tx, tmux)
  "$1" bind-key "$CCAR_CANCEL_KEY" run-shell "$(printf '%q' "$here/bin/cc-cancel")"
  install_server_hooks "$1"
  start_monitor
}

# tmux on the ccar fallback socket.
tx() { tmux -L "$CCAR_TMUX_SOCKET" "$@"; }

# Everything under these directories is private: pane ids, paths, usage.
prepare_state_dirs() {
  umask 077
  mkdir -p "$CCAR_STATE_DIR" "$CCAR_PANES_DIR"
  chmod 700 "$CCAR_STATE_DIR" "$CCAR_PANES_DIR"
}

# TERM is overridden for the outer attach only (see CCAR_OUTER_TERM). Never returns.
attach_session() {
  local -a attach_env=()
  [ -n "${CCAR_OUTER_TERM:-}" ] && attach_env+=(TERM="$CCAR_OUTER_TERM")
  exec env "${attach_env[@]}" tmux -L "$CCAR_TMUX_SOCKET" attach -t "$CCAR_TMUX_SESSION"
}

# Launch claude in a new window of the fallback session, creating the session if
# it is not up, and register the pane. Prints the window id.
open_claude_window() { # $1 = directory, $2... = claude's own arguments
  local dir="$1" name win pane socket; shift
  name="$(basename -- "$dir")"
  if tx has-session -t "$CCAR_TMUX_SESSION" 2>/dev/null; then
    win="$(tx new-window -P -F '#{window_id}' -t "$CCAR_TMUX_SESSION:" -c "$dir" -n "$name")" || return 1
  else
    win="$(umask "$launch_umask"; tmux -L "$CCAR_TMUX_SOCKET" -f "$CCAR_TMUX_CONF" new-session -d -P -F '#{window_id}' \
             -s "$CCAR_TMUX_SESSION" -c "$dir" -n "$name")" || return 1
  fi
  tx set-option -w -t "$win" @ccar_dir "$dir"
  # Creating a window with -n turns automatic-rename off for it, which would pin
  # the name and hide the live status glyph. Put the operator's own setting back.
  if [ "$(tx show-options -gv automatic-rename 2>/dev/null)" = on ]; then
    tx set-option -w -t "$win" automatic-rename on
  fi
  pane="$(tx display-message -p -t "$win" '#{pane_id}')"
  socket="$(tx display-message -p '#{socket_path}')"
  tx send-keys -t "$pane" -l "$(claude_shell_line "$@")"
  tx send-keys -t "$pane" Enter
  register_pane "$socket" "$CCAR_TMUX_SESSION" "$pane" "$dir"
  printf '%s' "$win"
}

# Reopen one window per directory, continuing its last conversation where one
# exists, and focus $1's window (the first when $1 is empty or unmatched). $2
# names a directory that always starts fresh: the launch directory when it was not
# one of the open tabs, so a bare `claude` there means what it means everywhere
# else. Does not attach.
rebuild_session() { # $1 = dir to focus; $2 = dir to start fresh, or ""; $3.. = dirs to open, in order
  local focus="$1" fresh="$2" dir win first_win="" focus_win=""; shift 2
  local -a args
  prepare_state_dirs
  forget_dead_panes
  for dir in "$@"; do
    args=()
    if [ "$dir" != "$fresh" ] && [ "$(transcript_count "$dir")" -gt 0 ]; then args=(-c); fi
    win="$(open_claude_window "$dir" "${args[@]}")" || return 1
    [ -n "$first_win" ] || first_win="$win"
    if [ "$dir" = "$focus" ]; then focus_win="$win"; fi
  done
  [ -n "$first_win" ] || return 1   # nothing built
  watch_server tx
  tx select-window -t "${focus_win:-$first_win}"
}
