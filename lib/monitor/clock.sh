# shellcheck shell=bash
# True wall-clock time, reconciled against the host.
#
# On WSL2 (and some VMs) the guest clock can freeze in the past when the host
# sleeps and only re-syncs lazily, so `date +%s` reads BEHIND true wall time
# after a resume. Every timing decision here is epoch math against an absolute
# resets_at, so a lagging "now" makes us over-wait and paint a wrong countdown.
# We reconcile against an external true-time source (the Windows host clock by
# default) and carry the difference as clock_offset, added to every `date +%s`
# via now_epoch. We do NOT touch the system clock (that needs root); we only fix
# the monitor's own notion of "now", which is sufficient because resets_at is an
# absolute server epoch, not derived from the local clock.
clock_offset=0          # seconds to add to `date +%s` to get true wall time
clock_last_resync=0     # raw `date +%s` at the last reconcile attempt (gates cadence)
clock_host_down=0       # 1 while the host clock cannot be read, so that is logged once
# Command that prints the true wall-clock UNIX epoch. Default reads the Windows
# host clock (WSL); 100% local, no network. Set CCAR_HOST_TIME_CMD="" to disable
# reconciliation (offset stays 0 -> identical to plain `date`), e.g. on native
# Linux where systemd-timesyncd already keeps the clock honest.
CCAR_HOST_TIME_CMD="${CCAR_HOST_TIME_CMD-powershell.exe -NoProfile -Command '[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()'}"
CCAR_CLOCK_RESYNC_SECONDS="${CCAR_CLOCK_RESYNC_SECONDS:-600}"  # min gap between reconciles
CCAR_CLOCK_DRIFT_WARN_SECONDS="${CCAR_CLOCK_DRIFT_WARN_SECONDS:-5}"  # log when offset shifts more than this

host_epoch() { # prints the external true-time epoch, or nothing on failure
  [ -n "$CCAR_HOST_TIME_CMD" ] || return 1
  local out
  out="$(timeout 5 sh -c "$CCAR_HOST_TIME_CMD" 2>/dev/null | tr -dc '0-9')"
  # Sanity-gate: a plausible current epoch is 10 digits (>= 2001, < 2286). This
  # rejects empty output, error text, and millisecond epochs that would yield a
  # wild offset.
  case "$out" in
    [1-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) printf '%s' "$out" ;;
    *) return 1 ;;
  esac
}

# Recompute clock_offset from the external source. Rate-limited to once per
# CCAR_CLOCK_RESYNC_SECONDS (measured on the RAW clock, which still ticks after a
# resume even when offset is wrong) UNLESS $1 = "force" — used at the moments that
# matter most (a detected suspend jump, and right around a wait).
reconcile_clock() {
  [ -n "$CCAR_HOST_TIME_CMD" ] || return 0
  local raw host new
  raw="$(date +%s)"
  if [ "${1:-}" != force ] && [ $((raw - clock_last_resync)) -lt "$CCAR_CLOCK_RESYNC_SECONDS" ]; then
    return 0
  fi
  clock_last_resync="$raw"
  if ! host="$(host_epoch)"; then
    [ "$clock_host_down" = 1 ] || log "clock reconcile: host time unavailable; keeping offset ${clock_offset}s"
    clock_host_down=1
    return 0
  fi
  clock_host_down=0
  new=$((host - raw))
  local delta=$((new - clock_offset)); delta="${delta#-}"  # abs change since last offset
  [ "$delta" -ge "$CCAR_CLOCK_DRIFT_WARN_SECONDS" ] && \
    log "clock reconcile: local clock now ${new}s behind host (was ${clock_offset}s) — corrected the monitor's wait math"
  clock_offset="$new"
}

now_epoch() { echo $(( $(date +%s) + clock_offset )); }  # true wall-clock "now"
