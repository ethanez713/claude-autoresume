# shellcheck shell=bash
# Who hit the limit, and who is still paused when it lifts.

# Per-pane rate-limit latch (the monitor's memory of who got limited):
#   pane_latch[paneref] = seen  — per-pane evidence: we answered its choice
#                                 prompt, or its screen showed the pause message
#                       = usage — account-level evidence only (usage >= limit
#                                 while this pane showed nothing itself)
#   pane_snap[paneref]  = hash of the pane's screen when it last looked paused;
#                         "unchanged since then" is the resume-safety signal
#   pane_snap_ok[paneref] = 1 once the snapshot is trustworthy: taken from a
#                         screen that showed the pause message, or settled (two
#                         consecutive scans identical — a latch can fire while a
#                         pane is still painting, and a snapshot of a moving
#                         screen would make the gate see phantom "activity")
#   pane_parked[paneref] = 1 when the hourglass should show. A seen latch always,
#                         a usage latch only when the pause message is in its
#                         scrollback, or a fresh Mod claim whose state is parked.
#                         This, not the bare latch, drives the wait glyph — an idle
#                         pane swept into a usage latch by account-wide usage is
#                         latched (for resume safety) but not parked, so it keeps
#                         its own idle/working glyph instead of the hourglass. A
#                         Mod claim never latches: the plugin resumes that pane,
#                         and the hourglass is only the glyph.
# In-memory only: a restarted monitor re-derives latches from the pause screens,
# which stay painted until something is sent to the pane.
# (=() matters: bash 5.1 + set -u treats a declared-but-never-assigned array as
# unbound when expanding ${#arr[@]}.)
declare -A pane_latch=()
declare -A pane_snap=()
declare -A pane_snap_ok=()
declare -A pane_parked=()
declare -A prompt_last_dismiss=()  # paneref -> epoch we last answered its rate-limit choice prompt (cooldown)
last_scan_epoch=0                  # raw epoch of the last scan_panes; deep idle's hourly backstop

screen_shows_limit() { # $1 = screen text: pause message anywhere on the visible screen
  [ -n "$1" ] && printf '%s\n' "$1" | grep -E -i -q "$CCAR_DETECT_REGEX"
}

# Pause message in the pane's recent output (visible screen + last N history
# lines). A paused pane keeps the message in its transcript even when UI chrome
# (todo checklist, spinner) has pushed it off the visible screen entirely.
history_shows_limit() { # $1 = paneref
  txp "$1" capture-pane -p -S "-${CCAR_DETECT_HISTORY_LINES:-60}" -t "$(pr_pane "$1")" 2>/dev/null \
    | grep -E -i -q "$CCAR_DETECT_REGEX"
}

read_resets_at() { # prints epoch or nothing
  python3 - "$CCAR_STATE_JSON" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        v = json.load(f).get("resets_at")
    print(int(v) if v else "")
except Exception:
    print("")
PY
}

read_state_json() { # prints "used_percentage<US>resets_at<US>captured_at" (fields empty when absent)
  # Fields are separated by US (ASCII 0x1f), NOT tab/space: the reader splits with
  # IFS=$'\x1f', and because US is not an IFS-whitespace char an EMPTY middle field
  # (e.g. resets_at=null) is preserved as its own field. With a tab/space
  # separator bash would collapse the empty field and shift captured_at into
  # resets, silently breaking the "clear" reading.
  python3 - "$CCAR_STATE_JSON" <<'PY'
import json, sys
used = resets = captured = ""
try:
    d = json.load(open(sys.argv[1]))
    if d.get("used_percentage") is not None: used = str(d["used_percentage"])
    if d.get("resets_at") is not None: resets = str(int(d["resets_at"]))
    if d.get("captured_at") is not None: captured = str(int(d["captured_at"]))
except Exception:
    pass
print(used + "\x1f" + resets + "\x1f" + captured)
PY
}

# state.json is (re)written by the status line only while a session is actively
# rendering it; once everything pauses it stops changing. usage_state() runs on
# EVERY poll and every wait iteration, and it used to shell out to python3 each
# time just to parse this tiny file — thousands of interpreter startups across a
# multi-hour idle wait. Each python3 (~30 MB RSS) bumps the WSL2 VM's memory
# high-water mark, which the VM does not hand back to Windows, so the guest keeps
# looking bloated long after the spawns are gone. We cache the parsed fields
# keyed on the file's mtime: python3 runs only when the file actually changed
# (i.e. a session is live and writing it), and NOT AT ALL while idle/paused. A
# missing file needs no python at all. `stat` is a ~100 KB coreutils call —
# orders of magnitude lighter than a python startup — so the steady-state idle
# cost drops to one stat per poll.
#
# IMPORTANT: the cache lives in these globals and refresh_state_cache() must run
# in the MAIN shell, not a subshell — scan_panes (its only caller) runs directly
# in the loop, so the mtime it records persists across polls. usage_state() below
# only READS these globals, so it stays safe to call inside $(...).
state_cache_mtime="__unset__"
state_used="" ; state_resets="" ; state_captured=""
refresh_state_cache() { # updates state_used/state_resets/state_captured, re-parsing only when state.json changes
  local mtime
  mtime="$(stat -c %y "$CCAR_STATE_JSON" 2>/dev/null)" || mtime=""   # sub-second: two renders can share a second
  if [ -z "$mtime" ]; then
    [ "$state_cache_mtime" = "" ] && return          # already reflects "no file"
    state_cache_mtime="" ; state_used="" ; state_resets="" ; state_captured=""
  elif [ "$mtime" != "$state_cache_mtime" ]; then
    IFS=$'\x1f' read -r state_used state_resets state_captured < <(read_state_json)
    state_cache_mtime="$mtime"
  fi
}

# The status line's used_percentage, interpreted ONLY inside its validity window.
# The status line renders (and writes state.json) while sessions are active, then
# goes silent when everything pauses — so the file is often STALE precisely when
# the monitor is working. Trusting a stale number either way caused real bugs
# (a pre-reset >=95 kept re-triggering detection in a 5s busy-loop after the
# window had already reset). Rules:
#   limited — used >= CCAR_LIMIT_PCT and its own resets_at is still in the
#             future (a limit reading self-expires at its reset)
#   clear   — used < CCAR_LIMIT_PCT and captured within
#             CCAR_USAGE_FRESH_SECONDS (a clear reading is only a veto while
#             fresh; sessions were rendering the status line moments ago)
#   unknown — anything else (missing file, unpatched status line, stale data):
#             fall back to per-pane screen evidence alone
usage_state() { # echoes limited | clear | unknown — reads the cache refreshed by scan_panes
  local used="$state_used" resets="$state_resets" captured="$state_captured" now
  [ -n "$used" ] || { echo unknown; return; }
  now=$(now_epoch)
  if awk -v used="$used" -v limit="${CCAR_LIMIT_PCT:-95}" 'BEGIN{exit !(used+0 >= limit+0)}'; then
    if [ -n "$resets" ] && [ "$now" -lt "$resets" ]; then
      echo limited
    else
      echo unknown
    fi
  elif [ -n "$captured" ] && [ $((now - captured)) -le "${CCAR_USAGE_FRESH_SECONDS:-600}" ]; then
    echo clear
  else
    echo unknown
  fi
}

unlatch_pane() { # $1 = paneref
  local p="$1"
  unset 'pane_latch[$p]' 'pane_snap[$p]' 'pane_snap_ok[$p]' 'pane_parked[$p]'
}

# Is the selection marker (❯) currently sitting on the "stop and wait" line?
# We isolate the menu line that IS the wait option (matches CCAR_LIMIT_PROMPT_REGEX)
# and check whether that exact line carries the marker. This is the ground truth
# for "pressing Enter now picks 'stop and wait'", independent of how many options
# the menu has or where the cursor happened to start.
prompt_wait_selected() { # $1 = screen text; returns 0 if the wait-option line is the selected one
  local line
  line="$(printf '%s\n' "$1" | grep -E -i "$CCAR_LIMIT_PROMPT_REGEX" | tail -n1)"
  [ -n "$line" ] || return 1
  printf '%s\n' "$line" | grep -E -q "${CCAR_LIMIT_PROMPT_MARKER:-^[[:space:]]*(❯|>)}"
}

# Newer Claude Code interposes a CHOICE prompt the instant the limit is hit, ahead
# of the normal pause screen:
#       What do you want to do?
#     ❯ 1. Stop and wait for limit to reset
#       2. Upgrade your plan
# While it's up it BLOCKS text entry, so a later resume "continue" can't land. We
# pick "Stop and wait" to fall through to the pause screen — the MOMENT we see the
# menu, NOT at reset time (this runs on every scan, and scan runs every poll).
#
# The menu WRAPS, so a fixed "Up Up" is unreliable: if the cursor didn't start
# where we assumed, wrapping can leave it on "Upgrade" and a blind Enter would
# select the wrong thing. Instead we STEP the selection and, after each keypress,
# re-read the pane to CONFIRM the marker (❯) landed on the wait line before we
# ever press Enter. If we can't get there within CCAR_LIMIT_PROMPT_MAX_NAV steps
# we do NOT confirm (better to leave the menu up for the next pass than to pick
# "Upgrade"). Stepping one key at a time and verifying also makes a false trigger
# safer than the old approach: on a screen that merely QUOTES the menu we send at
# most a few Ups and NEVER an Enter. A per-pane cooldown (set before we act, so it
# holds whether we confirmed or bailed) stops us from re-navigating the input box
# that returns afterward, and the caller vetoes entirely when usage reads clear.
dismiss_limit_prompt() { # $1 = paneref, $2 = its captured screen; returns 0 only if it confirmed
  [ -n "${CCAR_LIMIT_PROMPT_REGEX:-}" ] || return 1   # empty regex => feature disabled
  local p="$1" pane tail now last tries max
  tail="$(printf '%s\n' "$2" | grep -v '^[[:space:]]*$' | tail -n "${CCAR_PROMPT_TAIL_LINES:-15}")"
  [ -n "$tail" ] && printf '%s\n' "$tail" | grep -E -i -q "$CCAR_LIMIT_PROMPT_REGEX" || return 1
  now=$(now_epoch); last="${prompt_last_dismiss[$p]:-0}"
  [ $((now - last)) -lt "${CCAR_PROMPT_COOLDOWN_SECONDS:-15}" ] && return 1  # acted on it recently
  prompt_last_dismiss[$p]=$now       # one attempt per cooldown, whether we confirm or bail
  pane="$(pr_pane "$p")"
  thaw_before_send "$p"
  max="${CCAR_LIMIT_PROMPT_MAX_NAV:-6}"
  for ((tries = 0; tries < max; tries++)); do
    if prompt_wait_selected "$(capture "$p")"; then
      txp "$p" send-keys -t "$pane" "${CCAR_LIMIT_PROMPT_CONFIRM:-Enter}"
      return 0
    fi
    # shellcheck disable=SC2086 # nav step is an intentionally word-split key name
    txp "$p" send-keys -t "$pane" ${CCAR_LIMIT_PROMPT_NAV_STEP:-Up}
    sleep "${CCAR_LIMIT_PROMPT_NAV_PAUSE:-0.3}"   # let the menu redraw the new selection
  done
  log "rate-limit menu up but the marker never landed on 'stop and wait' in $max steps — not confirming this pass"
  return 1
}

# One pass over every watched pane: glyphs for all of them, choice-prompt
# answers and latches for claude only. Called on every poll of the main loop
# AND every iteration of a wait, so a pane that pauses mid-wait is still
# caught, and a latched pane's snapshot tracks the last screen that positively
# looked paused (robust to redraws/resizes while the pause message stays
# visible). A fresh sub-limit usage reading vetoes BOTH the prompt answer and
# the text latch — that is what stops a conversation that merely displays the
# limit phrase (or quotes the choice menu) from triggering key injection while
# the account is demonstrably not limited. A fresh Mod claim skips the latch
# entirely (the plugin resumes that pane) but still answers the choice dialog.
scan_panes() {
  local p scr ustate was busy_file
  attached=()                # re-probe each scan: attaching must light the indicator back up
  note_scan_gap
  refresh_state_cache        # main-shell context, so the mtime cache persists across polls
  ustate="$(usage_state)"
  # Before publish_busy: the hourglass reads pane_parked, and a Mod flip has to
  # be visible on the publish this scan does.
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    sync_mod_claim "$p" || true
  done <<<"$poll_panes"
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    publish_busy "$p"
  done <<<"$poll_busy"
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    # Every consumer of $scr below is gated on the account looking limited or on
    # this pane already being latched. With a clear reading and no latch — the
    # normal state — capturing it is a tmux round-trip whose result is discarded.
    scr=""
    if [ "$ustate" != clear ] || [ -n "${pane_latch[$p]:-}" ]; then
      scr="$(capture "$p")"
    fi
    if [ -n "${pane_mod[$p]:-}" ]; then
      # The plugin cannot see this dialog. Answer it; do not latch.
      if [ "$ustate" != clear ]; then
        dismiss_limit_prompt "$p" "$scr" || true
      fi
      continue
    fi
    if [ "$ustate" != clear ] && dismiss_limit_prompt "$p" "$scr"; then
      [ "${pane_latch[$p]:-}" ] || log "rate-limit choice prompt on a pane — selected 'Stop and wait'; latched it as limited"
      pane_latch[$p]=seen
      pane_parked[$p]=1                   # answered its own prompt — it will resume
      continue   # screen is mid-redraw; snapshot it on the next pass
    fi
    was="${pane_latch[$p]:-}"
    if [ "$ustate" != clear ] && screen_shows_limit "$scr"; then
      [ "$was" = seen ] || log "pane latched as limited (pause message on screen)"
      pane_latch[$p]=seen
      pane_parked[$p]=1                   # pause message on its own screen — it will resume
      pane_snap[$p]="$(hash_of "$scr")"
      pane_snap_ok[$p]=1                  # snapshot of an actual pause screen — trusted
    elif [ "$ustate" = limited ] && [ -z "$was" ]; then
      log "pane latched as limited (account usage >= ${CCAR_LIMIT_PCT:-95}%)"
      pane_latch[$p]=usage
      # Latched by account-wide usage alone. Only park it (and show the hourglass)
      # if the pause message is actually in its scrollback — the same history test
      # should_resume() gates a usage latch on. An idle pane that was never paused
      # is latched for safety but stays unparked, so it keeps its own idle glyph.
      history_shows_limit "$p" && pane_parked[$p]=1
      pane_snap[$p]="$(hash_of "$scr")"
      pane_snap_ok[$p]=0                  # provisional until the screen settles
    elif [ -n "$was" ] && [ "${pane_snap_ok[$p]:-0}" != 1 ]; then
      # Latched without ever seeing the pause message on screen (usage/prompt
      # latch): chase the screen until two consecutive scans agree, then freeze
      # the snapshot. A pane still repainting at latch time would otherwise pin
      # a mid-paint snapshot and the resume gate would see phantom activity.
      if [ -n "${pane_snap[$p]:-}" ] && [ "$(hash_of "$scr")" = "${pane_snap[$p]}" ]; then
        pane_snap_ok[$p]=1
      else
        pane_snap[$p]="$(hash_of "$scr")"
        pane_snap_ok[$p]=0
      fi
    fi
  done <<<"$poll_panes"
  # A pane that dies mid-turn would otherwise stay "working" forever, animating a
  # window that is gone and pinning the taskbar glyph on. Also drop its hook
  # state file: a kill -9'd claude never fires SessionEnd, so this prune loop is
  # the only reaper for it. Prune against poll_busy (not poll_panes) so a grok
  # pane's glyph is not wiped every scan.
  local live=$'\n'"$poll_busy"$'\n'
  for p in "${!pane_busy[@]}"; do
    case "$live" in
      *$'\n'"$p"$'\n'*) ;;
      *)
        unset 'pane_busy[$p]' 'pane_busy_snap[$p]' 'pane_hook_veto[$p]' 'pane_hook_veto_logged[$p]' 'pane_kind[$p]' \
          'pane_hook_seen[$p]' 'pane_sub_seen[$p]' 'pane_mod[$p]' 'pane_idle_since[$p]'
        busy_file="${CCAR_BUSY_DIR:-$CCAR_STATE_DIR/busy}/$(pane_key "$p")"
        rm -f "$busy_file" "$busy_file.sub" "$busy_file.mod" \
          "$(dirname "$busy_file")/.$(basename "$busy_file").sublock" 2>/dev/null
        ;;
    esac
  done
  live=$'\n'"$poll_registry"$'\n'
  for p in "${!pane_latch[@]}"; do
    case "$live" in *$'\n'"$p"$'\n'*) ;; *) unlatch_pane "$p" ;; esac
  done
  publish_any_busy    # poll_sleep skips its own call when the animation is off
  apply_freeze
  idle_epoch last_scan_epoch   # deep idle's hourly backstop is measured from this scan
}

# Resume gate, evaluated per latched pane at reset time. Resume when:
#   a) the pause message is on the visible screen AND the screen is static
#      (double-capture CCAR_SETTLE_SECONDS apart) — a paused TUI is frozen,
#      active work repaints every second; or
#   b) the screen is byte-identical to the snapshot from when it last looked
#      paused — untouched since the pause, even if UI chrome hides the message;
#      a usage-only latch (no per-pane evidence ever) additionally needs the
#      message in recent history, so an idle pane that was never interrupted
#      is not injected just because the account was limited.
# Anything else means the pane changed since it was paused (user typed, resumed
# by hand, new output) — skip it rather than inject into work we can't see.
# A fresh Mod claim also says no: the latch may have been taken the scan before
# the claim appeared, and the plugin sends its own resume.
should_resume() { # $1 = paneref
  local p="$1" scr h
  mod_owned "$p" && return 1
  foreground_is_claude "$p" || return 1   # quit during the wait: its pause text outlives it, above a shell prompt
  scr="$(capture "$p")"
  h="$(hash_of "$scr")"
  if screen_shows_limit "$scr"; then
    sleep "${CCAR_SETTLE_SECONDS:-2}"
    [ "$(hash_of "$(capture "$p")")" = "$h" ] && return 0
    return 1   # showing the message but repainting => active work; never inject
  fi
  if [ "${pane_snap_ok[$p]:-0}" = 1 ] && [ "$h" = "${pane_snap[$p]:-}" ]; then
    [ "${pane_latch[$p]}" = seen ] && return 0
    history_shows_limit "$p" && return 0
  fi
  return 1
}
