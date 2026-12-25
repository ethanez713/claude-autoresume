# shellcheck shell=bash
# How long to wait for the reset, the countdown meanwhile, and the resume itself.

backoff_idx=0                     # resumes that failed in a row; indexes CCAR_BACKOFF_MINUTES
status_active=0                   # 1 while a retry countdown is painted in status-right, so we can wipe it when the limit clears on its own
status_text=""                    # the countdown last painted, so an unchanged one does not re-pack the window list

# Distinct "<socket>\t<session id>" among live registered panes — the countdown is
# painted on every session that currently has a watched pane. The id is asked of
# tmux because the name in the registry goes stale when the session is renamed.
live_sessions() {
  local f socket pane session
  [ -d "$CCAR_PANES_DIR" ] || return
  for f in "$CCAR_PANES_DIR"/*; do
    [ -e "$f" ] || continue
    IFS=$'\t' read -r socket _ pane _ <"$f" || continue
    session="$(tmux -S "$socket" display-message -p -t "$pane" '#{session_id}' 2>/dev/null)"
    [ -n "$session" ] && printf '%s\t%s\n' "$socket" "$session"
  done | sort -u
}

# The countdown changes status-right's width with no tmux hook firing, so the
# window list is re-packed (bin/cc-status-rows) whenever its text changes.
# It sits beside the operator's own status-right: a session value hides the global one.
status_set() { # $1 = text
  local socket session own repack=0
  [ "$1" = "$status_text" ] || repack=1
  status_text="$1"
  while IFS=$'\t' read -r socket session; do
    [ -n "$socket" ] || continue
    own="$(tmux -S "$socket" show-options -gqv status-right 2>/dev/null)"
    tmux -S "$socket" set-option -t "$session" status-right "$1 $own" 2>/dev/null
    [ "$repack" -eq 1 ] && "$here/bin/cc-status-rows" "$socket"
  done < <(live_sessions)
  status_active=1
}

status_clear() {
  local socket session
  while IFS=$'\t' read -r socket session; do
    [ -n "$socket" ] || continue
    tmux -S "$socket" set-option -u -t "$session" status-right 2>/dev/null
    "$here/bin/cc-status-rows" "$socket"
  done < <(live_sessions)
  status_text=""
  status_active=0
}

# The newest pause message and the line it may wrap onto. The rest of the screen
# is conversation, where any clock time could be mistaken for the reset.
pause_message() { # $1 = screen text
  printf '%s\n' "$1" | grep -E -i -A1 "$CCAR_DETECT_REGEX" | tail -n 2
}

parse_screen_time() { # $1: pause message, $2: true-now epoch; prints next-future epoch or nothing
  # Fallback only — used when the status line gave us no resets_at epoch. The
  # message is like "resets 4am (America/New_York)"; if a tz name is present we
  # interpret the clock time in THAT zone (so it's correct regardless of the
  # machine's timezone), else we fall back to local time. "now" is passed in as
  # the reconciled wall-clock epoch (not datetime.now()) so the "already passed ->
  # roll to tomorrow" logic stays correct even when the local clock has drifted.
  python3 - "$1" "$2" <<'PY'
import re, sys
from datetime import datetime, timedelta

text = sys.argv[1]
now_epoch = int(sys.argv[2])

tz = None
mtz = re.search(r'\(([A-Za-z]+(?:/[A-Za-z0-9_+-]+)*)\)', text)
if mtz:
    try:
        from zoneinfo import ZoneInfo
        tz = ZoneInfo(mtz.group(1))
    except Exception:
        tz = None

m = re.search(r'\b(\d{1,2})(?::(\d{2}))?\s*([ap]m)\b', text, re.I)
if m:
    hour, minute = int(m[1]) % 12, int(m[2] or 0)
    if m[3].lower() == "pm":
        hour += 12
else:
    m = re.search(r'\b(\d{1,2}):(\d{2})\b', text)
    if not m:
        print("")
        raise SystemExit
    hour, minute = int(m[1]), int(m[2])
if not (0 <= hour <= 23 and 0 <= minute <= 59):
    print("")
    raise SystemExit
now = datetime.fromtimestamp(now_epoch, tz)
t = now.replace(hour=hour, minute=minute, second=0, microsecond=0)
if t <= now:  # bare times roll over midnight
    t += timedelta(days=1)
print(int(t.timestamp()))
PY
}

backoff_target() { # $1 = now epoch; echoes target epoch using current $backoff_idx
  # shellcheck disable=SC2206 # intentional word-split of the configured list
  local -a steps=($CCAR_BACKOFF_MINUTES)
  local i=$backoff_idx
  [ "$i" -ge "${#steps[@]}" ] && i=$((${#steps[@]} - 1))
  echo "$(( $1 + steps[i] * 60 ))"
}

compute_wait() { # $1 = a limited pane's screen text (fallback parse); echoes "<epoch> <mode>"
  local screen="${1:-}" now resets target parsed max capped
  now=$(now_epoch)
  max=$((now + CCAR_MAX_WAIT_SECONDS))
  # An implausibly distant target means a stale or rolled-over time, so try now.
  # Once a try has failed the target may be real (a weekly limit), so back off
  # rather than typing the resume text every few seconds until then.
  capped="$now capped"
  [ "$backoff_idx" -gt 0 ] && capped="$(backoff_target "$now") backoff"

  # 1) Authoritative reset epoch from the status line (timezone-independent). When
  #    present we trust it over any on-screen text.
  resets="$(read_resets_at)"
  if [ -n "$resets" ]; then
    target=$((resets + CCAR_RESET_MARGIN_SECONDS))
    if [ "$target" -gt "$now" ]; then
      [ "$target" -gt "$max" ] && { echo "$capped"; return; }
      echo "$target reset"
    elif [ "$backoff_idx" -eq 0 ]; then
      # Reset time already passed — the classic "machine slept through 4am" case.
      # The window is open now, so resume promptly. If the resume doesn't clear
      # the limit, backoff_idx advances and we drop to backoff below next pass
      # instead of busy-resuming on the same stale timestamp.
      echo "$now reset-passed"
    else
      echo "$(backoff_target "$now") backoff"
    fi
    return
  fi

  # 2) No epoch available: parse a clock time off the pause screen.
  parsed="$(parse_screen_time "$(pause_message "$screen")" "$now")"
  if [ -n "$parsed" ] && [ "$parsed" -gt "$now" ]; then
    target=$((parsed + CCAR_RESET_MARGIN_SECONDS))
    # A bare "4am" parsed after it already passed rolls to *tomorrow* (~24h away);
    # the cap turns that into an immediate resume so a slept-through reset with no
    # epoch doesn't strand the session for a day.
    [ "$target" -gt "$max" ] && { echo "$capped"; return; }
    echo "$target parsed"
    return
  fi

  # 3) Backoff.
  echo "$(backoff_target "$now") backoff"
}

wait_until() { # $1 = target epoch, $2 = mode; returns 1 if cancelled
  # The target is an ABSOLUTE wall-clock epoch and we re-read the clock every
  # iteration, so a suspend/resume that overshoots the target still fires within
  # one poll (~10s of wake) instead of waiting out a frozen relative timer.
  local target="$1" mode="$2" now remaining mins step before after
  while :; do
    [ -e "$CANCEL_FILE" ] && return 1
    refresh_poll_panes
    scan_panes   # a pane hitting the limit mid-wait still gets latched + its choice prompt answered promptly
    [ "${#pane_latch[@]}" -gt 0 ] || return 0   # every pane closed, or went to its mod
    reconcile_clock   # rate-limited; keeps a long wait honest if the clock drifts
    now=$(now_epoch)
    remaining=$((target - now))
    [ "$remaining" -le 0 ] && return 0
    mins=$(((remaining + 59) / 60))
    if [ "$mode" = backoff ]; then
      status_set "⏳ retry in ${mins}m"
    elif [ "$status_active" -eq 1 ]; then
      status_clear   # the status line already names the reset time
    fi
    step=$((remaining < 10 ? remaining : 10))
    before=$(date +%s); sleep "$step"; after=$(date +%s)
    # A sleep that took far longer than asked means the machine suspended. Force an
    # immediate clock reconcile (the guest clock may have frozen during suspend and
    # now lags real time) so the next iteration's now_epoch reflects true wall time
    # and we fire on schedule instead of waiting out a stale offset.
    if [ $((after - before)) -gt $((step + 30)) ]; then
      log "wall clock jumped ~$((after - before - step))s during wait (machine likely slept) — reconciling clock and re-checking reset"
      reconcile_clock force
    fi
  done
}

send_resume() { # $1 = paneref
  local p="$1" pane text; pane="$(pr_pane "$p")"
  thaw_before_send "$p"
  if [ -n "${CCAR_RESUME_PREKEYS:-}" ]; then
    # shellcheck disable=SC2086 # prekeys are intentionally word-split key names
    txp "$p" send-keys -t "$pane" $CCAR_RESUME_PREKEYS
    sleep 1
  fi
  # Clear any residual content in the input box BEFORE typing. Without this, stale
  # text already in a pane's prompt (e.g. a half-typed "/resume") — or the leading
  # characters of our own send being dropped while the TUI is busy rendering — can
  # ride along, so the submitted line is no longer exactly CCAR_RESUME_TEXT. We
  # observed exactly this: with 4 panes resumed by the same send, one submitted
  # "/resume the above workflow" (the "continue" prefix lost, a stale "/resume"
  # left in place), which Claude then ran as a slash command and failed. Clearing
  # first guarantees the submitted message is the resume prompt and never a slash
  # command. The clear keys are configurable because which binding empties the
  # input is TUI-specific (C-u kills the line in Claude Code's prompt).
  if [ -n "${CCAR_RESUME_CLEAR:-}" ]; then
    # shellcheck disable=SC2086 # clear keys are intentionally word-split key names
    txp "$p" send-keys -t "$pane" $CCAR_RESUME_CLEAR
    sleep 0.3
  fi
  # Belt-and-suspenders: a leading "/" makes Claude treat the line as a slash
  # command, not a prompt. Strip any leading slashes so the resume text is always
  # submitted as a plain message even if CCAR_RESUME_TEXT is misconfigured.
  text="$CCAR_RESUME_TEXT"
  while [ "${text#/}" != "$text" ]; do text="${text#/}"; done
  txp "$p" send-keys -t "$pane" -l "$text"
  sleep 0.3 # let the TUI ingest the text before Enter so it isn't swallowed
  txp "$p" send-keys -t "$pane" Enter
}
