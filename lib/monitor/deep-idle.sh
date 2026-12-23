# shellcheck shell=bash
# Stop polling altogether while every pane is idle, until a hook reports activity.

deep_idle_fd=""                   # fifo for the fork-free quiet pause; see ensure_deep_idle_fd

# Seconds since the epoch, no fork. The quiet loop must not call `date`.
idle_epoch() { printf -v "$1" '%(%s)T' -1; }

# /dev/null is at EOF, so a timed read on it returns at once. A fifo opened
# read-write and never written has no EOF and no data, so read -t blocks for
# the whole timeout. One fd for the life of the process.
ensure_deep_idle_fd() {
  [ -n "$deep_idle_fd" ] && return 0
  local fifo
  fifo="$(mktemp -u -p "${TMPDIR:-/tmp}" ccar-idle.XXXXXX)" || return 1
  mkfifo "$fifo" || return 1
  exec {deep_idle_fd}<>"$fifo" || { rm -f "$fifo"; return 1; }
  rm -f "$fifo"
}

idle_pause() { read -t "$1" -u "$deep_idle_fd" || true; } # $1 = seconds, fractional ok

# True when .activity is old enough that a quiet monitor may stop scanning.
# A missing stamp means hooks are not reporting, so the poll stays on.
activity_is_quiet() {
  local act now mtime need="${CCAR_DEEP_IDLE_AFTER_SECONDS:-300}"
  act="${CCAR_BUSY_DIR:-$CCAR_STATE_DIR/busy}/.activity"
  [ -f "$act" ] || return 1
  idle_epoch now
  mtime=$(stat -c %Y "$act" 2>/dev/null) || return 1
  [ $(( now - mtime )) -ge "$need" ]
}

# Every watched pane published idle, nothing latched, no rc failure in
# progress, and no recent hook. ask/limit/bg/1 all keep the normal poll:
# a dialog, a parked limit, background work, and a live turn still need it.
deep_idle_ready() {
  [ "${#pane_busy[@]}" -gt 0 ] || return 1
  local p
  for p in "${!pane_busy[@]}"; do
    [ "${pane_busy[$p]}" = 0 ] || return 1
  done
  [ "${#pane_latch[@]}" -eq 0 ] || return 1
  [ "${#rc_failed_since[@]}" -eq 0 ] || return 1
  activity_is_quiet
}

# The pid of every tmux server holding a polled pane. A server whose last window
# closes exits before any tmux hook can run, and it leaves its socket file
# behind, so its vanished pid is the only sign a quiet monitor can see.
server_pids() {
  local pr socket seen="|"
  while IFS= read -r pr; do
    [ -n "$pr" ] || continue
    socket="$(pr_socket "$pr")"
    case "$seen" in *"|$socket|"*) continue ;; esac
    seen+="$socket|"
    tmux -S "$socket" display-message -p '#{pid}' 2>/dev/null
  done <<<"$poll_registry"
}

# Block until a hook touches .activity, the wall clock jumps (suspend/resume),
# a watched tmux server exits, the hourly backstop elapses, or the operator
# cancels. No tmux, no date, no sleep inside the loop: the pause is a timed read
# on the fifo above.
deep_idle_wait() {
  ensure_deep_idle_fd || return 0
  local -a pids=()
  mapfile -t pids < <(server_pids)
  local refresh_ms="${CCAR_BUSY_REFRESH_MS:-2000}"
  [ "$refresh_ms" -gt 0 ] 2>/dev/null || refresh_ms=2000
  local budget="${CCAR_DEEP_IDLE_SCAN_SECONDS:-3600}"
  local sec=$(( refresh_ms / 1000 )) ms=$(( refresh_ms % 1000 ))
  local chunk step_s
  printf -v chunk '%d.%03d' "$sec" "$ms"
  # Same overrun test as wait_until (step + 30). A sub-second chunk still
  # counts as one second so a second-boundary tick is not a suspend.
  step_s=$sec
  [ "$step_s" -lt 1 ] && step_s=1
  local dir="${CCAR_BUSY_DIR:-$CCAR_STATE_DIR/busy}"
  local act="$dir/.activity" marker="$dir/.idle-mark" focus="$dir/.focus" power
  # An event that lands while the marker is created has to wake us. -nt
  # compares against the marker, so a touch that finishes before the marker
  # exists would otherwise sleep until the next event or the hourly scan, and
  # that touch may be the only UserPromptSubmit of a long turn.
  local stamp stamp2
  stamp=$(stat -c %y "$act" 2>/dev/null) || return 0
  : >"$marker" 2>/dev/null || return 0
  stamp2=$(stat -c %y "$act" 2>/dev/null) || return 0
  [ "$stamp" = "$stamp2" ] || return 0
  local now before after pid
  while :; do
    [ -e "$CANCEL_FILE" ] && return 0
    [ -f "$act" ] && [ "$act" -nt "$marker" ] && return 0
    for pid in "${pids[@]}"; do [ -d "/proc/$pid" ] || return 0; done
    idle_epoch now
    # Freezing: a pane coming due, the power source flipping, or a pane leaving
    # view (cc-thaw stamps .focus) each need a scan.
    [ "$freeze_next_due" -gt 0 ] && [ "$now" -ge "$freeze_next_due" ] && return 0
    if [ -n "$freeze_power" ]; then
      if freeze_wanted; then power=1; else power=0; fi
      [ "$power" = "$freeze_power" ] || return 0
    fi
    [ -f "$focus" ] && [ "$focus" -nt "$marker" ] && return 0
    [ $(( now - last_scan_epoch )) -ge "$budget" ] && return 0
    idle_epoch before
    idle_pause "$chunk"
    idle_epoch after
    if [ $(( after - before )) -gt $(( step_s + 30 )) ]; then
      log "wall clock jumped ~$((after - before - step_s))s during deep idle (machine likely slept) — reconciling clock and scanning"
      reconcile_clock force
      return 0
    fi
  done
}

# Enter and leave each close the stats window, so the quiet stretch is its own
# near-zero sample instead of being folded into the next hour. Clearing
# rc_last_check makes the following rc_check ignore its 30s gate: the bridge
# can fail while we are asleep, and the previous check may be only a poll ago.
run_deep_idle() {
  stats_emit force
  deep_idle_wait
  stats_emit force
  rc_last_check=0
}
