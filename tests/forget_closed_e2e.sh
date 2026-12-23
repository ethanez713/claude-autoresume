#!/usr/bin/env bash
# The tmux hooks that drop a closed pane's registry row the moment it closes,
# on a throwaway server with its own registry. Run: tests/forget_closed_e2e.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
sock="$tmp/forget.sock"
trap 'tmux -S "$sock" kill-server 2>/dev/null; rm -rf "$tmp"' EXIT

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$3', want '$2')"; fi; }

mkdir -p "$tmp/panes"
cat > "$tmp/config.sh" <<EOF
source "$repo/config.example.sh"
CCAR_STATE_DIR="$tmp"
CCAR_PANES_DIR="$tmp/panes"
EOF
export CCAR_CONFIG="$tmp/config.sh"
# shellcheck source=/dev/null
source "$CCAR_CONFIG"
here="$repo"
# shellcheck source=/dev/null
source "$repo/lib/ccar-lib.sh"

tm() { tmux -S "$sock" "$@"; }
rows() { find "$tmp/panes" -type f | wc -l | tr -d ' '; }
row_for() { [ -e "$tmp/panes/$1" ] && echo kept || echo gone; }
settle_to() { for _ in $(seq 50); do [ "$(rows)" = "$1" ] && return 0; sleep 0.1; done; return 1; }

tm -f /dev/null new-session -d -s t 'sleep 300'
for i in 1 2 3; do tm new-window -d -t t: 'sleep 300'; done
for w in 0 1 2 3; do
  printf '%s\t%s\t%s\t%s\n' "$sock" t "$(tm display-message -p -t "t:$w" '#{pane_id}')" "$tmp" >"$tmp/panes/w$w"
done
printf '%s\t%s\t%s\t%s\n' "$tmp/other.sock" t %1 "$tmp" >"$tmp/panes/foreign"
install_server_hooks tm

tm kill-window -t t:1
settle_to 4
is "given a killed window, its row is dropped at once" "gone" "$(row_for w1)"
is "and the other windows' rows stay"                  "kept" "$(row_for w0)"
is "and another server's row with the same pane id stays" "kept" "$(row_for foreign)"

tm send-keys -t t:2 C-c
settle_to 3
is "given a window whose program exits, its row is dropped at once" "gone" "$(row_for w2)"

tm kill-server
sleep 0.5
is "given the whole server gone, its remaining rows stay for reopen" "kept" "$(row_for w3)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
