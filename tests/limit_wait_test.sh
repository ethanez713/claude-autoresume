#!/usr/bin/env bash
# When the monitor treats the account as limited, how long it waits, and what it
# types at the reset. No tmux: txp records the keys. Run: tests/limit_wait_test.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export CCAR_CONFIG="$repo/config.example.sh"
# shellcheck source=/dev/null
source "$repo/bin/monitor.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
CCAR_LOG=/dev/null
CCAR_HOST_TIME_CMD=""
CCAR_STATE_JSON="$tmp/state.json"
CCAR_RESET_MARGIN_SECONDS=30
CCAR_MAX_WAIT_SECONDS=21600
CCAR_BACKOFF_MINUTES="2 4 8"

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$3', want '$2')"; fi; }

T0=1798003600   # 2026-12-23 00:26:40 in New York
now_epoch() { echo "$T0"; }
clock() { TZ=America/New_York date -d "@$1" '+%F %H:%M'; }
state() { # $1 = used, $2 = resets_at, $3 = captured_at
  printf '{"used_percentage": %s, "resets_at": %s, "captured_at": %s}\n' "$1" "$2" "$3" >"$CCAR_STATE_JSON"
  refresh_state_cache
}
wait_mode() { local at mode; read -r at mode <<<"$(compute_wait "${1:-}")"; printf '%s %s' "$((at - T0))" "$mode"; }

echo "usage_state"
rm -f "$CCAR_STATE_JSON"; refresh_state_cache
check "no reading is unknown" unknown "$(usage_state)"
state 97.5 $((T0 + 60)) $((T0 - 9999))
check "over the threshold holds until its own reset, however old" limited "$(usage_state)"
state 97.5 $((T0 - 60)) "$T0"
check "and expires with it" unknown "$(usage_state)"
state 40 $((T0 + 60)) $((T0 - 10))
check "a fresh reading below is clear" clear "$(usage_state)"
state 40 $((T0 + 60)) $((T0 - 601))
check "a stale one is unknown" unknown "$(usage_state)"
state 40 null "$T0"
check "a missing reset does not shift the fields" clear "$(usage_state)"
state '"1); system(\"touch '"$tmp"'/ran\"); (1"' $((T0 + 60)) "$T0"
usage_state >/dev/null
[ -e "$tmp/ran" ] && bad "the reading is data, never awk code" || ok "the reading is data, never awk code"
printf 'not json' >"$CCAR_STATE_JSON"; refresh_state_cache
check "a corrupt file is unknown" unknown "$(usage_state)"

echo "compute_wait"
state 100 $((T0 + 3600)) "$T0"; backoff_idx=0
check "waits for the reset plus the margin" "3630 reset" "$(wait_mode)"
state 100 $((T0 - 3600)) "$T0"
check "a reset slept through resumes now" "0 reset-passed" "$(wait_mode)"
backoff_idx=1
check "and backs off once that has failed" "240 backoff" "$(wait_mode)"
state 100 $((T0 + 90000)) "$T0"; backoff_idx=0
check "an implausible reset is tried at once" "0 capped" "$(wait_mode)"
backoff_idx=9
check "then backed off, holding at the longest step" "480 backoff" "$(wait_mode)"
rm -f "$CCAR_STATE_JSON"; backoff_idx=0
weekly="You've hit your weekly limit · resets 4pm (America/New_York)"
check "a distant time on screen is tried at once" "0 capped" "$(wait_mode "$weekly")"
backoff_idx=1
check "then backed off, not retried every few seconds" "240 backoff" "$(wait_mode "$weekly")"
backoff_idx=0
check "no reset anywhere backs off" "120 backoff" "$(wait_mode "You've hit your session limit")"

echo "reset time on the pause screen"
at() { clock "$(parse_screen_time "$(pause_message "$1")" "$T0")"; }
limit="You've hit your session limit · resets"
check "bare hour, in the zone it names" "2026-12-23 04:00" "$(at "$limit 4am (America/New_York)")"
check "with minutes"                    "2026-12-23 12:30" "$(at "$limit 12:30pm (America/New_York)")"
check "midnight is 12am"                "2026-12-24 00:10" "$(at "$limit 12:10am (America/New_York)")"
check "a three-part zone"               "2026-12-23 02:00" "$(at "$limit 4am (America/Argentina/Buenos_Aires)")"
check "a one-word zone"                 "2026-12-23 07:00" "$(at "$limit 12pm (UTC)")"
check "a time in the conversation above is ignored" "2026-12-23 04:00" \
  "$(at $'the standup moved to 9:15\n'"$limit 4am (America/New_York)")"
check "a message wrapped before its time" "2026-12-23 04:00" \
  "$(at $'You\'ve hit your session limit ·\nresets 4am (America/New_York)')"

echo "send_resume"
keys=""
txp() { shift; [ "$1" = send-keys ] && { shift 3; keys+="[$*]"; }; }
thaw_before_send() { :; }
sleep() { :; }
CCAR_RESUME_PREKEYS="" CCAR_RESUME_CLEAR="C-u" CCAR_RESUME_TEXT="continue"
send_resume $'s\t%1'
check "clears the box, types the text literally, submits" "[C-u][-l continue][Enter]" "$keys"
keys=""; CCAR_RESUME_TEXT="//resume the work"
send_resume $'s\t%1'
check "never types a slash command" "[C-u][-l resume the work][Enter]" "$keys"

echo "dismiss_limit_prompt"
menu() { # $1 = selected option
  local i; local -a opt=("" "1. Stop and wait for limit to reset" "2. Upgrade your plan" "3. Something else")
  for i in 1 2 3; do [ "$i" = "$1" ] && printf '❯ %s\n' "${opt[i]}" || printf '  %s\n' "${opt[i]}"; done
}
at_file="$tmp/at"
capture() { menu "$(cat "$at_file")"; }
txp() { shift; case "$*" in *Up*) local n; n="$(cat "$at_file")"; [ "$stuck" = 1 ] || echo $(( n > 1 ? n - 1 : 3 )) >"$at_file" ;; esac; keys+="[${*: -1}]"; }
answer() { # $1 = option the marker starts on
  echo "$1" >"$at_file"; keys=""; prompt_last_dismiss=()
  dismiss_limit_prompt $'s\t%1' "$(menu "$1")"
}
stuck=0
answer 1; check "already on 'stop and wait': confirms" "[Enter]" "$keys"
answer 3; check "steps up to it, then confirms"        "[Up][Up][Enter]" "$keys"
dismiss_limit_prompt $'s\t%1' "$(menu 1)"
check "not answered twice within the cooldown" "[Up][Up][Enter]" "$keys"
stuck=1
answer 2 && bad "a marker that never arrives reports failure" || ok "a marker that never arrives reports failure"
case "$keys" in *Enter*) bad "and never confirms the wrong option" ;; *) ok "and never confirms the wrong option" ;; esac

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
