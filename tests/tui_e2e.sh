#!/usr/bin/env bash
# The pick-list on a real terminal, a pane of a throwaway tmux server: what it
# prints, and that it always hands the terminal back. Run: tests/tui_e2e.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
sock="$tmp/tui.sock"
trap 'tmux -S "$sock" kill-server 2>/dev/null; rm -rf "$tmp"' EXIT

pass=0; fail=0
is() { if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"
       else fail=$((fail+1)); printf '  FAIL %s (got %q, want %q)\n' "$1" "$2" "$3"; fi; }
server() { tmux -S "$sock" "$@"; }
wait_for() { local i; for ((i = 0; i < 40; i++)); do eval "$1" 2>/dev/null && return 0; sleep 0.1; done; return 1; }
shown() { server capture-pane -p -t t | grep -q "$1"; }
cursor() { server display-message -p -t t '#{cursor_flag}'; }

cat >"$tmp/pick" <<STUB
source '$repo/bin/ccar-lib.sh'
picked="\$(printf '%s\n' /one /two /three | tui_multiselect)"
echo "\$? \$picked" | tr '\n' ' ' >"\$1"
STUB
server -f /dev/null new-session -d -s t -x 100 -y 20 'env HOME=/nonexistent bash --norc'
pick() { rm -f "$tmp/out"; server send-keys -t t "clear; bash '$tmp/pick' '$tmp/out'" Enter; wait_for 'shown "Reopen which" && [ "$(cursor)" = 0 ]'; }

pick
is "the cursor is hidden while it is up" "$(cursor)" 0
server send-keys -t t Down Space Enter
wait_for '[ -s "$tmp/out" ]'
is "the rows left ticked are printed" "$(cat "$tmp/out" 2>/dev/null)" "0 /one /three "
wait_for '[ "$(cursor)" = 1 ]'; is "the cursor comes back" "$(cursor)" 1

pick
server send-keys -t t Up Space Enter
wait_for '[ -s "$tmp/out" ]'
is "unticking the last row is not a cancel" "$(cat "$tmp/out" 2>/dev/null)" "0 /one /two "

pick
server send-keys -t t q
wait_for '[ -s "$tmp/out" ]'
is "q prints nothing and fails" "$(cat "$tmp/out" 2>/dev/null)" "1  "

pick
server send-keys -t t C-c
wait_for '[ "$(cursor)" = 1 ]'; is "Ctrl-C brings the cursor back" "$(cursor)" 1

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
