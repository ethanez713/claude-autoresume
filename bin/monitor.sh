#!/usr/bin/env bash
# claude-autoresume monitor — watches every registered claude pane
# (the registry CCAR_PANES_DIR, written by cc-run, spanning your own tmux server
# and the ccar fallback) for the account-wide rate limit, waits until the window
# resets (resets_at from state.json, else pane-text time, else backoff), then
# resumes the paused sessions.
#
# Detection is a per-pane LATCH, not a point-in-time text match: when a pane
# shows evidence it hit the limit (the choice prompt we answer, the pause
# message anywhere on its screen, or the account usage crossing the limit), the
# monitor flags it and remembers a snapshot of its paused screen. At reset time
# it resumes each latched pane unless there is positive evidence it un-paused
# (screen changed since the pause / actively repainting). This guards BOTH ways:
# no "continue" into a pane that wasn't limited or is mid-work (false positive),
# and no paused pane skipped because UI chrome (todo list, spinner) pushed the
# pause message around the screen (false negative). A pane with a fresh Mod
# handoff file is the exception: the plugin resumes it, so it is not latched.
# The choice prompt is still answered here — the plugin cannot see that dialog —
# and a parked claim still drives the hourglass. Usage readings from the
# status line are only trusted inside their validity window: a >=limit reading
# until its own resets_at passes, a clear reading while fresh — a stale number
# is treated as unknown, never as truth. 100% local: no network, bash + tmux +
# python stdlib.
set -u

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "${CCAR_CONFIG:-$here/config.sh}"

# shellcheck source=/dev/null
source "$here/lib/ccar-freeze.sh"
for _part in "$here"/lib/monitor/*.sh; do
  # shellcheck source=/dev/null
  source "$_part"
done

CANCEL_FILE="$CCAR_STATE_DIR/cancel"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$CCAR_LOG"; }

# One limit episode: wait for the reset, then resume every pane still paused.
resume_after_reset() {
  # Any latched pane's screen feeds the pane-text time fallback in compute_wait.
  local first="" target mode p resumed="" stuck=0
  for p in "${!pane_latch[@]}"; do first="$p"; break; done
  read -r target mode <<<"$(compute_wait "$(capture "$first")")"
  log "limit latched on ${#pane_latch[@]} pane(s); waiting until $(date -d "@$target" '+%F %T') ($mode)"
  if ! wait_until "$target" "$mode"; then
    rm -f "$CANCEL_FILE"
    status_clear
    log "cancelled during wait — monitor exiting (cc-run restarts it)"
    exit 0
  fi
  # The latch set is the resume set — panes limited at detection or that latched
  # during the wait. A pane opened during the wait never latches (no evidence),
  # so it is never injected; a latched pane that died is dropped here.
  for p in "${!pane_latch[@]}"; do
    if ! pane_alive "$p"; then unlatch_pane "$p"; continue; fi
    if should_resume "$p"; then
      send_resume "$p"
      resumed+="$p"$'\n'
    else
      log "skipping a latched pane: screen changed since the pause and no limit message is visible (resumed by hand?)"
      unlatch_pane "$p"
    fi
  done
  resumed="${resumed%$'\n'}"
  if [ -z "$resumed" ]; then
    backoff_idx=0
    status_clear
    log "no latched pane needed a resume"
  else
    log "resume sent to $(count "$resumed") pane(s)"
    sleep "${CCAR_GRACE_SECONDS:-15}"
    # A pane whose screen still shows the pause message did not un-pause: keep
    # its latch so the next pass retries (compute_wait escalates to backoff on a
    # stale resets_at). A pane that repainted is running again — unlatch it.
    while IFS= read -r p; do
      [ -z "$p" ] && continue
      if pane_alive "$p" && screen_shows_limit "$(capture "$p")"; then
        stuck=$((stuck + 1))
      else
        unlatch_pane "$p"
      fi
    done <<<"$resumed"
    if [ "$stuck" -gt 0 ]; then
      backoff_idx=$((backoff_idx + 1))
      log "still limited after resume ($stuck pane(s)) — escalating backoff (idx $backoff_idx)"
    else
      backoff_idx=0
      status_clear
      log "resumed $(count "$resumed") pane(s)"
    fi
  fi
}

# When sourced (tests), expose the functions but don't enter the loop.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi

log "monitor started (pid $$)"
# Never leave a session frozen behind a monitor that is no longer around to
# thaw it on AC. (cc-thaw still thaws a frozen pane the moment it is viewed.)
trap 'thaw_all_frozen "monitor exiting"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
idle_since=0
status_clear   # a monitor killed mid-wait leaves its countdown behind
while :; do
  if [ -e "$CANCEL_FILE" ]; then
    rm -f "$CANCEL_FILE"
    status_clear
    log "cancelled by operator — monitor exiting (cc-run restarts it)"
    exit 0
  fi
  if deep_idle_ready; then
    run_deep_idle
    # Cancel is handled at the top. A wake for it must not scan first.
    [ -e "$CANCEL_FILE" ] && continue
  fi
  # No registered pane still alive? Allow a grace window (covers launch races and
  # cutover) before exiting — the next `claude` launch restarts the monitor.
  refresh_poll_panes
  if [ -z "$poll_registry" ]; then
    # A dead pane left at published 0 still satisfies deep idle, which skips
    # this check. Drop it so the grace timer keeps running. SessionEnd's stamp
    # is what wakes a quiet monitor to notice the pane is gone.
    pane_busy=()
    now=$(date +%s)
    [ "$idle_since" -eq 0 ] && idle_since=$now
    if [ $((now - idle_since)) -ge "${CCAR_IDLE_EXIT_SECONDS:-60}" ]; then
      log "no live registered panes for ${CCAR_IDLE_EXIT_SECONDS:-60}s — monitor exiting"
      exit 0
    fi
    sleep "$CCAR_POLL_SECONDS"
    continue
  fi
  idle_since=0

  reconcile_clock   # rate-limited; ensures compute_wait sees a true "now"
  install_busy_format
  scan_panes
  if [ "${#pane_latch[@]}" -gt 0 ]; then
    resume_after_reset
  elif [ "$status_active" -eq 1 ]; then
    # Nothing is latched, but a countdown is still painted — the limit cleared on
    # its OWN (e.g. the window reset after a failed resume escalated to backoff),
    # so none of the resume/resolution paths above ran to wipe it. Clear it now so
    # the tab doesn't keep showing a stale "retry in Xm" long after the reset.
    status_clear
    log "no active limit but a countdown was still shown — cleared it"
  fi
  rc_check
  stats_polls=$(( stats_polls + 1 ))
  stats_emit
  poll_sleep
done
