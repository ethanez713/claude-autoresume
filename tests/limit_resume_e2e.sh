#!/usr/bin/env bash
# End-to-end: a real monitor.sh takes a pane from the limit's choice menu,
# through the wait, to the resume at the reset, on a throwaway tmux server. The
# panes run a scripted stand-in named `claude`; nothing calls Anthropic.
# Run: tests/limit_resume_e2e.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || { bad "$1"; printf '       want: %q\n       got:  %q\n' "$3" "$2"; }; }

tmp="$(mktemp -d)"
sock="$tmp/limit.sock"
monitor=""
cleanup() {
  [ -n "$monitor" ] && kill "$monitor" 2>/dev/null
  tmux -S "$sock" kill-server 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
tm() { tmux -S "$sock" "$@"; }
wait_for() { # $1 = predicate command string, $2 = seconds
  local i=0
  while ! eval "$1" 2>/dev/null; do i=$((i + 1)); [ "$i" -ge $(($2 * 5)) ] && return 1; sleep 0.2; done
}

mkdir -p "$tmp/state/panes" "$tmp/state/busy" "$tmp/bin"
cp "$(command -v bash)" "$tmp/bin/claude"   # the monitor only types into a pane whose command is claude
cat >"$tmp/config.sh" <<CONF
source "$repo/config.example.sh"
CCAR_STATE_DIR="$tmp/state"
CCAR_PANES_DIR="$tmp/state/panes"
CCAR_BUSY_DIR="$tmp/state/busy"
CCAR_STATE_JSON="$tmp/state/state.json"
CCAR_STATS_JSONL="$tmp/state/stats.jsonl"
CCAR_LOG="$tmp/state/monitor.log"
CCAR_HOST_TIME_CMD=""
CCAR_FREEZE_WHEN=never
CCAR_POLL_SECONDS=1
CCAR_SETTLE_SECONDS=1
CCAR_GRACE_SECONDS=1
CCAR_RESET_MARGIN_SECONDS=0
CONF

# The menu opens with the marker on the wrong option, so a blind Enter upgrades.
cat >"$tmp/limited" <<'STUB'
at=2
while :; do
  clear
  printf 'What do you want to do?\n'
  [ $at = 1 ] && printf '❯ ' || printf '  '; printf '1. Stop and wait for limit to reset\n'
  [ $at = 2 ] && printf '❯ ' || printf '  '; printf '2. Upgrade your plan\n'
  IFS= read -rsn1 key
  [ "$key" = $'\e' ] && { read -rsn2 _; at=$((3 - at)); continue; }
  [ -z "$key" ] && break
done
printf '%s\n' "$at" >"$OUT/choice"
clear
printf "You've hit your session limit · resets 4am\n\n"
while IFS= read -r line; do printf '%s\n' "$line" >>"$OUT/typed"; clear; echo working; done
STUB
# Claude was quit during the wait: the pause text is still on screen, above a shell.
cat >"$tmp/quit" <<'STUB'
printf "You've hit your session limit · resets 4am\n\n"
sleep 4
STUB

add() { # $1 = window name, $2 = command
  local pane; pane="$(tm new-window -d -P -F '#{pane_id}' -t t: -n "$1" -e "OUT=$tmp/$1.out" "$2")"
  mkdir -p "$tmp/$1.out"
  printf '%s\tt\t%s\t%s\n' "$sock" "$pane" "$tmp" >"$tmp/state/panes/$1"
}
tm -f /dev/null new-session -d -s t -x 100 -y 20 'sleep 300'
add limited "'$tmp/bin/claude' '$tmp/limited'"
# -m gives each command its own process group, as an interactive shell does.
add quit "bash -mc \"'$tmp/bin/claude' '$tmp/quit'; cat >>'$tmp/quit.out/typed'\""
sleep 0.5
reset=$(( $(date +%s) + 10 ))
printf '{"used_percentage": 100, "resets_at": %d, "captured_at": %d}\n' "$reset" "$(date +%s)" >"$tmp/state/state.json"

status_right() { tm display-message -p -t "$1" '#{status-right}'; }
tm set-option -g status-right 'mine'
CCAR_CONFIG="$tmp/config.sh" bash -c 'source "$1"; status_set "⏳ retry in 5m"' _ "$repo/bin/monitor.sh"
eq "a retry countdown keeps the operator's own status-right" "$(status_right t)" "⏳ retry in 5m mine"

CCAR_CONFIG="$tmp/config.sh" "$repo/bin/monitor.sh" >/dev/null 2>&1 & monitor=$!

wait_for '[ -s "$tmp/limited.out/choice" ]' 8
eq "the menu is answered with 'stop and wait', from the other option" "$(cat "$tmp/limited.out/choice" 2>/dev/null)" "1"
wait_for 'grep -q "limit latched" "$tmp/state/monitor.log"' 5
sleep 0.5
eq "the wait for the reset clears a dead monitor's countdown and paints none" "$(status_right t)" "mine"
[ -e "$tmp/limited.out/typed" ] && bad "nothing is typed before the reset" || ok "nothing is typed before the reset"
tm rename-session -t t renamed
wait_for '[ -s "$tmp/limited.out/typed" ]' 15
[ "$(date +%s)" -ge "$reset" ] && ok "the resume waits for the reset" || bad "the resume waits for the reset"
wait_for 'grep -q "resumed 1 pane" "$tmp/state/monitor.log"' 8
sleep 1
eq "the paused session gets the resume text once" "$(cat "$tmp/limited.out/typed" 2>/dev/null)" "continue"
eq "nothing is typed into the shell Claude was quit to" "$(cat "$tmp/quit.out/typed" 2>/dev/null)" ""
eq "status-right is still the operator's own after the resume" "$(status_right renamed)" "mine"

[ "$fail" -eq 0 ] || cat "$tmp/state/monitor.log"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
