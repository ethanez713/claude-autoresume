# shellcheck shell=bash
# Panes the Claude Code mod resumes itself, which the monitor must leave alone.

declare -A pane_mod=()            # paneref -> 1 while a fresh Mod claim is held; gates the once-only ownership log

# Fresh when the Mod rewrote <pane>.mod within CCAR_MOD_FRESH_SECONDS. Mtime,
# not the epoch in the file: that epoch is the plugin's clock, and the rewrite
# itself is the heartbeat (every 60s; the window is three of those, so one
# dropped rewrite does not bounce the pane back). A state other than
# watch|parked is still a claim — the plugin has the pane — but it does not park.
# Optional $2 is a varname set to watch, parked, or empty.
mod_owned() { # $1 = paneref
  # `claim`, not `state`: printf -v of the caller's varname would write this
  # function's own local if the names matched, and the caller would see "".
  local f now mtime claim=""
  if [ -n "${2:-}" ]; then
    printf -v "$2" '%s' ""
  fi
  cache_pane_key "$1"
  f="${CCAR_BUSY_DIR:-$CCAR_STATE_DIR/busy}/${pane_key_cache[$1]}.mod"
  [ -f "$f" ] || return 1
  if ! held_while_frozen "$1" "$f"; then
    idle_epoch now
    mtime=$(stat -c %Y "$f" 2>/dev/null) || return 1
    [ "$now" -lt "$scan_gap_until" ] && now=$(( now - scan_gap ))
    [ $(( now - mtime )) -le "${CCAR_MOD_FRESH_SECONDS:-180}" ] || return 1
  fi
  IFS=$'\t' read -r claim _ <"$f" 2>/dev/null || true
  case "$claim" in
    watch|parked) ;;
    *) claim="" ;;
  esac
  if [ -n "${2:-}" ]; then
    printf -v "$2" '%s' "$claim"
  fi
  return 0
}

# The plugin has a resume to send, whatever the claim's age: a wake from sleep can
# find it expired just as that resume comes due.
mod_awaits_resume() { # $1 = paneref
  local claim=""
  cache_pane_key "$1"
  read -r claim _ 2>/dev/null <"${CCAR_BUSY_DIR:-$CCAR_STATE_DIR/busy}/${pane_key_cache[$1]}.mod"
  [ "$claim" = parked ]
}

# A frozen session cannot rewrite its claim, so the claim holds however old it is.
# At the thaw it is renewed on the plugin's behalf, which gives the plugin the
# usual window to rewrite it. Without this the pane expires a few minutes into
# every freeze, and an idle screen that merely quotes the pause text is typed into.
held_while_frozen() { # $1 = paneref, $2 = its claim file
  local dir="${pane_frozen_scope[$1]:-}"
  [ -n "$dir" ] || return 1
  scope_frozen "$dir" && return 0
  unset 'pane_frozen_scope[$1]'
  touch -c "$2" 2>/dev/null
  return 1
}

# While the machine sleeps the plugin cannot rewrite its claim, and on wake this
# monitor may scan first. Without the allowance it would take the pane and type
# into it while the plugin sends its own resume.
scan_gap=0        # seconds the last long gap between scans lasted
scan_gap_until=0  # raw epoch until which claims are aged without that gap
note_scan_gap() {
  local now
  idle_epoch now
  if [ "${last_scan_epoch:-0}" -gt 0 ] && [ $(( now - last_scan_epoch )) -gt 60 ]; then
    scan_gap=$(( now - last_scan_epoch ))
    scan_gap_until=$(( now + ${CCAR_MOD_FRESH_SECONDS:-180} ))
  fi
}

# Mirror a fresh Mod claim onto the hourglass and drop any latch. Runs before
# publish_busy so a watch↔parked flip is the glyph this scan, not the next one.
# A claim that just went stale clears the parked bit the plugin set; the latch
# pass puts it back when the pane is actually paused.
sync_mod_claim() { # $1 = paneref; returns 0 when the claim is fresh
  local p="$1" state=""
  if mod_owned "$p" state; then
    if [ -z "${pane_mod[$p]:-}" ]; then
      log "Mod owns this pane — not latching or resuming it"
      pane_mod[$p]=1
    fi
    unset 'pane_latch[$p]' 'pane_snap[$p]' 'pane_snap_ok[$p]'
    if [ "$state" = parked ]; then
      pane_parked[$p]=1
    else
      unset 'pane_parked[$p]'
    fi
    return 0
  fi
  if [ -n "${pane_mod[$p]:-}" ]; then
    log "Mod claim expired — this pane is monitored here again"
    unset 'pane_mod[$p]' 'pane_parked[$p]'
  fi
  return 1
}
