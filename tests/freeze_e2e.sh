#!/usr/bin/env bash
# shellcheck disable=SC2034 # globals are read by the sourced monitor
# Idle freeze end to end: real systemd --user scopes, a real tmux server with a
# client attached, the real thaw hooks. Skips when no user manager is reachable.
# Run: tests/freeze_e2e.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export CCAR_CONFIG="$repo/config.example.sh"
# shellcheck source=/dev/null
source "$repo/bin/monitor.sh"
CCAR_FREEZE_WHEN=always
export CCAR_FREEZE_SLICE="ccartest$$"
scope_pre=()
freeze_launch_prefix scope_pre
if [ "${#scope_pre[@]}" -eq 0 ]; then
  echo "skip: no systemd --user manager"
  exit 0
fi

tmp="$(mktemp -d)"
sock="$tmp/sock"
# The hooks run bin/cc-thaw, which loads its own config: point it at this run's dirs.
printf 'source %q\nCCAR_BUSY_DIR=%q\nCCAR_PANES_DIR=%q\nCCAR_FREEZE_WHEN=always\n' "$CCAR_CONFIG" "$tmp/busy" "$tmp/panes" >"$tmp/config.sh"
export CCAR_CONFIG="$tmp/config.sh"
CCAR_BUSY_DIR="$tmp/busy"; CCAR_PANES_DIR="$tmp/panes"
mkdir -p "$CCAR_BUSY_DIR" "$CCAR_PANES_DIR"
CCAR_LOG="$tmp/log"
CCAR_SETTLE_SECONDS=1
client=""
cleanup() {
  thaw_all_frozen cleanup
  [ -n "$client" ] && kill "$client" 2>/dev/null
  tmux -S "$sock" kill-server 2>/dev/null
  systemctl --user stop "ccartest$$.slice" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$3', want '$2')"; fi; }

# A pane process that never stops ticking, so frozen vs live shows in its CPU.
worker="$(printf ' %q' "${scope_pre[@]}") bash -c 'while :; do :; sleep 0.05; done'"
tmux -S "$sock" -f /dev/null new-session -d -s e2e -x 120 -y 30 "exec$worker"
tmux -S "$sock" new-window -d -t e2e: "exec$worker"
TERM=xterm-256color script -qfc "tmux -S '$sock' attach -t e2e:0" /dev/null >/dev/null 2>&1 &
client=$!
for _ in $(seq 50); do [ -n "$(tmux -S "$sock" list-clients 2>/dev/null)" ] && break; command sleep 0.1; done

pane_of() { tmux -S "$sock" display-message -p -t "e2e:$1" '#{pane_id}'; }
dir_of() { local d; scope_of_pid "$(tmux -S "$sock" display-message -p -t "e2e:$1" '#{pane_pid}')" d; printf '%s' "$d"; }
state() { if scope_frozen "$(dir_of "$1")"; then echo frozen; else echo live; fi; }
wakes() { local pid; pid="$(tmux -S "$sock" display-message -p -t "e2e:$1" '#{pane_pid}')"; awk '/^voluntary_ctxt/{print $2}' "/proc/$pid/status"; }
settle() { for _ in $(seq 30); do [ "$(state "$1")" = "$2" ] && return 0; command sleep 0.1; done; return 1; }

p0="$sock"$'\t'"$(pane_of 0)"
p1="$sock"$'\t'"$(pane_of 1)"
check "panes launch inside a ccar scope" y "$([ -n "$(dir_of 0)" ] && [ -n "$(dir_of 1)" ] && echo y)"

poll_registry="$p0"$'\n'"$p1"; poll_panes="$poll_registry"
pane_busy=(); pane_busy[$p0]=0; pane_busy[$p1]=0
idle_epoch now
pane_idle_since=(); pane_idle_since[$p0]=$((now - 9999)); pane_idle_since[$p1]=$((now - 9999))
apply_freeze
check "the window on screen stays live" live "$(state 0)"
check "the idle window out of view freezes" frozen "$(state 1)"
t0=$(wakes 1); command sleep 1; t1=$(wakes 1)
check "a frozen pane never wakes" 0 "$((t1 - t0))"

tmux -S "$sock" select-window -t e2e:1
settle 1 live
check "switching to it thaws it at once (hook)" live "$(state 1)"
check "the hook stamps .focus" y "$([ -f "$CCAR_BUSY_DIR/.focus" ] && echo y)"
t0=$(wakes 1); command sleep 1; t1=$(wakes 1)
check "a thawed pane runs again" y "$([ $((t1 - t0)) -gt 0 ] && echo y)"

apply_freeze
check "the window left behind freezes on the next pass" frozen "$(state 0)"
dead="$(dir_of 0)"
tmux -S "$sock" kill-window -t e2e:0
for _ in $(seq 30); do [ -d "$dead" ] || break; command sleep 0.1; done
check "closing a frozen pane lets it exit (exits hook thaws it)" n "$([ -d "$dead" ] && echo y || echo n)"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
