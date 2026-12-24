# shellcheck shell=bash
# When a pane is frozen and thawed (CCAR_FREEZE_WHEN; the mechanism is in lib/ccar-freeze.sh).
declare -A pane_idle_since=()  # paneref -> raw epoch this monitor first saw it idle, this idle stretch
declare -A thaw_hooks_on=()    # socket -> tmux server pid the thaw hooks were installed on
declare -A pane_frozen_scope=() # paneref -> scope dir while frozen, until mod_owned sees the thaw
freeze_power=""                # freeze_wanted at the last apply_freeze (1|0); deep idle wakes when it flips
freeze_next_due=0              # raw epoch the next idle pane comes due for a freeze; 0 = none
frozen_count=0                 # panes frozen after the last apply_freeze, for stats

# The thaw path has to be on a server before anything there is frozen, and a
# server started before this feature never had it. Index 49 keeps an operator's
# own hook on the same event (see install_server_hooks in lib/ccar-lib.sh).
ensure_thaw_hooks() { # $1 = socket
  local s="$1" pid thaw ev
  pid="$(tmux -S "$s" display-message -p '#{pid}' 2>/dev/null)"
  [ -n "$pid" ] || return 1
  [ "${thaw_hooks_on[$s]:-}" = "$pid" ] && return 0
  thaw="$(printf '%q' "$here/bin/cc-thaw") '#{socket_path}'"
  for ev in client-attached client-session-changed session-window-changed window-pane-changed; do
    tmux -S "$s" set-hook -g "${ev}[49]" "run-shell -b \"$thaw\"" 2>/dev/null || return 1
  done
  for ev in pane-exited after-kill-pane window-unlinked session-closed; do
    tmux -S "$s" set-hook -g "${ev}[49]" "run-shell -b \"$thaw exits\"" 2>/dev/null || return 1
  done
  thaw_hooks_on[$s]=$pid
}

thaw_all_frozen() { # $1 = why, for the log
  local -a fz=()
  local d p
  frozen_scopes fz
  for d in "${fz[@]}"; do
    scope_set_frozen "$d" 0 && log "thawed ${d##*/} ($1)"
  done
  for p in "${!pane_frozen_scope[@]}"; do mod_owned "$p"; done   # renew each claim, for the monitor that follows this one
  frozen_count=0
}

# A frozen claude would leave our keys unread in its tty; thaw it first and give
# the TUI a moment to wake. Its idle clock restarts, so the turn the keys start
# has time to announce itself before the next freeze check.
thaw_before_send() { # $1 = paneref
  local pid dir now
  pid="$(txp "$1" display-message -p -t "$(pr_pane "$1")" '#{pane_pid}' 2>/dev/null)"
  [ -n "$pid" ] && scope_of_pid "$pid" dir && scope_frozen "$dir" || return 0
  scope_set_frozen "$dir" 0 || return 0
  idle_epoch now
  pane_idle_since[$1]=$now
  log "thawed pane $1 to send it keys"
  sleep 0.5
}

# Runs at the end of every scan, in the main shell. Freezes each claude pane
# that has been idle CCAR_FREEZE_IDLE_SECONDS, is on nobody's screen, and whose
# screen holds still for CCAR_SETTLE_SECONDS. Thaws a frozen pane that came into
# view (cc-thaw normally got there first) or whose mod has a resume to send,
# a frozen scope whose pane is gone, and everything once freezing stops applying.
apply_freeze() {
  local want=0 now p s pane dir seen ts last due
  freeze_wanted && want=1
  freeze_power=$want
  freeze_next_due=0
  frozen_count=0
  local -A sockets=() live=() scope=() seen_by=() age=() before=() touched=()
  if [ "$want" = 1 ]; then
    while IFS= read -r p; do
      [ -n "$p" ] && sockets[$(pr_socket "$p")]=1
    done <<<"$poll_registry"
    for s in "${!sockets[@]}"; do
      ensure_thaw_hooks "$s" || continue   # no thaw path, no freezing on that server
      while IFS=$'\t' read -r pane dir seen; do
        live[$dir]=1
        scope[$s$'\t'$pane]=$dir
        seen_by[$s$'\t'$pane]=$seen
      done < <(scopes_on_socket "$s")
    done
  fi
  local -a fz=() cand=()
  frozen_scopes fz
  for dir in "${fz[@]}"; do
    if [ "$want" = 0 ]; then
      scope_set_frozen "$dir" 0 && log "thawed ${dir##*/} (freezing no longer applies)"
    elif [ -z "${live[$dir]:-}" ]; then
      scope_set_frozen "$dir" 0 && log "thawed ${dir##*/} (its pane is gone)"
    fi
  done
  if [ "$want" = 0 ]; then
    pane_idle_since=()
    return 0
  fi
  idle_epoch now
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if mod_awaits_resume "$p"; then
      unset 'pane_idle_since[$p]'
      dir="${scope[$p]:-}"
      [ -n "$dir" ] && scope_frozen "$dir" && scope_set_frozen "$dir" 0 && log "thawed pane $p (it has a resume to send)"
      continue
    fi
    if [ "${pane_busy[$p]:-}" != 0 ]; then
      unset 'pane_idle_since[$p]'
      continue
    fi
    [ -n "${pane_idle_since[$p]:-}" ] || pane_idle_since[$p]=$now
    dir="${scope[$p]:-}"
    [ -n "$dir" ] || continue
    if scope_frozen "$dir"; then
      if [ "${seen_by[$p]}" = 1 ]; then
        scope_set_frozen "$dir" 0 && log "thawed pane $p (in view)"
      else
        pane_frozen_scope[$p]=$dir
        frozen_count=$((frozen_count + 1))
      fi
      continue
    fi
    [ "${seen_by[$p]}" = 1 ] && continue
    last=${pane_idle_since[$p]}
    load_hook_ts "$p" ts
    [ -n "$ts" ] && [ "$ts" -gt "$last" ] && last=$ts
    due=$(( last + ${CCAR_FREEZE_IDLE_SECONDS:-600} ))
    if [ "$now" -lt "$due" ]; then
      { [ "$freeze_next_due" = 0 ] || [ "$due" -lt "$freeze_next_due" ]; } && freeze_next_due=$due
      continue
    fi
    age[$p]=$(( now - last ))
    cand+=("$p")
  done <<<"$poll_panes"
  [ "${#cand[@]}" -gt 0 ] || return 0
  # A turn no hook announced (a background-task notification on a server nobody
  # is attached to) reads as idle; a screen that is still painting is the tell.
  for p in "${cand[@]}"; do before[$p]="$(hash_of "$(capture "$p")")"; done
  sleep "${CCAR_SETTLE_SECONDS:-2}"
  for p in "${cand[@]}"; do
    if [ "$(hash_of "$(capture "$p")")" != "${before[$p]}" ]; then
      due=$(( now + CCAR_POLL_SECONDS ))
      { [ "$freeze_next_due" = 0 ] || [ "$due" -lt "$freeze_next_due" ]; } && freeze_next_due=$due
      continue
    fi
    scope_set_frozen "${scope[$p]}" 1 || continue
    pane_frozen_scope[$p]=${scope[$p]}
    log "froze pane $p (idle ${age[$p]}s, not in view)"
    frozen_count=$((frozen_count + 1))
    touched[$(pr_socket "$p")]=1
  done
  # A client may have switched to a pane during the settle; its hook then ran
  # against a scope that was not frozen yet, so this pass is what thaws it.
  for s in "${!touched[@]}"; do
    while IFS=$'\t' read -r pane dir seen; do
      if [ "$seen" = 1 ] && scope_frozen "$dir"; then
        scope_set_frozen "$dir" 0 && log "thawed pane $s:$pane (came into view while freezing)"
        frozen_count=$((frozen_count - 1))
      fi
    done < <(scopes_on_socket "$s")
  done
}
