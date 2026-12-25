#!/usr/bin/env bash
# cc-status-rows against a real tmux server on a throwaway socket, attached by a
# real client so there is a width to pack for. Your own sessions are never touched.
# Run: tests/status_rows_e2e.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
sock="$tmp/rows.sock"
trap 'tmux -S "$sock" kill-server 2>/dev/null; rm -rf "$tmp"' EXIT

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$3', want '$2')"; fi; }
tm()  { tmux -S "$sock" "$@"; }
relayout() { "$repo/bin/cc-status-rows" "$sock"; }
line_text() { tm display-message -p -t t "$(tm show-options -qv -t t "status-format[$1]")" | sed 's/#\[[^]]*\]//g'; }
bar_text() { local r out=""; for ((r = 0; r < $1; r++)); do out+=" $(line_text "$r")"; done; printf '%s' "$out"; }
times_shown() { grep -o "\b$1:w" <<<"$2" | wc -l; }

tm -f /dev/null new-session -d -s t -n w0 -x 80 -y 24 'sleep 300'
tm set-option -g status-left-length 10 \; set-option -g status-right-length 20
for i in 1 2 3; do tm new-window -d -t t: -n "w$i" 'sleep 300'; done
TERM=xterm-256color COLUMNS=60 LINES=20 script -qfc "stty cols 60 rows 20; tmux -S '$sock' attach -t t" /dev/null </dev/null >/dev/null 2>&1 &
for _ in $(seq 50); do [ -n "$(tm list-clients -F x)" ] && break; sleep 0.1; done
is "a client is attached at 60 columns" "60" "$(tm list-clients -F '#{client_width}')"

relayout
is "given four short windows, when packed, the session keeps tmux's own status" \
   "" "$(tm show-options -qv -t t status)"

for i in $(seq 4 14); do tm new-window -d -t t: -n "window-number-$i" 'sleep 300'; done
relayout
lines="$(tm show-options -qv -t t status)"
is "given fifteen windows at 60 columns, when packed, the bar grows to 5 lines" "5" "$lines"
bar="$(bar_text "${lines:-1}")"
is "then window 1 renders exactly once"  1 "$(times_shown 1 "$bar")"
is "then window 9 renders exactly once"  1 "$(times_shown 9 "$bar")"
is "then window 14 renders exactly once" 1 "$(times_shown 14 "$bar")"
is "then line 0 carries status-left"      1 "$(grep -c '\[t\]' <<<"$(line_text 0)")"
is "then line 1 does not repeat it"       0 "$(grep -c '\[t\]' <<<"$(line_text 1)")"

for i in $(seq 4 14); do tm kill-window -t "t:$i"; done
relayout
is "given the extra windows closed, when packed, the bar returns to tmux's own status" \
   "" "$(tm show-options -qv -t t status)"

here="$repo"
# shellcheck source=/dev/null
source "$repo/lib/ccar-lib.sh"
status_becomes() { for _ in $(seq 50); do [ "$(tm show-options -qv -t t status)" = "$1" ] && return 0; sleep 0.1; done; return 1; }
install_server_hooks tm
for i in $(seq 4 14); do tm new-window -d -t t: -n "window-number-$i" 'sleep 300'; done
status_becomes 5; is "given the hooks installed, opening windows grows the bar on its own" \
   "5" "$(tm show-options -qv -t t status)"
for i in $(seq 4 14); do tm kill-window -t "t:$i"; done
status_becomes ""; is "and closing them shrinks it on its own" \
   "" "$(tm show-options -qv -t t status)"

# 60 columns less status-left leaves 56. Three windows take ~37 of those, which
# fits beside the job's 5 cells but neither beside its 60-cell cap nor beside the
# 25-cell "not ready" placeholder tmux prints for a job outside a redraw.
for i in 1 2 3; do tm kill-window -t "t:$i"; done
for i in 1 2; do tm new-window -d -t t: -n abcdefghij 'sleep 300'; done
tm set-option -g status-right-length 60 \; set-option -g status-right '#(printf 12345)'
relayout
is "given a short #() status-right under a long cap, the windows keep one line" \
   "" "$(tm show-options -qv -t t status)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
