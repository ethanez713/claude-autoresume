#!/usr/bin/env bash
# trim_file keeps the newest half of an oversized file, on a line boundary. No tmux.
# Run: tests/trim_test.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$repo/lib/monitor/stats.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then printf '  ok   %s\n' "$1"; else fail=1; printf "  FAIL %s (got '%s', want '%s')\n" "$1" "$3" "$2"; fi; }

seq -f 'line %05g' 1 1000 >"$tmp/log"
trim_file "$tmp/log" 100000
check "a file under the limit is untouched" 1000 "$(wc -l <"$tmp/log")"
trim_file "$tmp/log" 2000
check "the newest line is kept" "line 01000" "$(tail -n 1 "$tmp/log")"
check "the first kept line is whole" 10 "$(head -n 1 "$tmp/log" | tr -d '\n' | wc -c)"
check "about half the limit is left" yes "$([ "$(stat -c%s "$tmp/log")" -le 1000 ] && echo yes)"
trim_file "$tmp/missing" 10
check "a missing file is ignored" no "$([ -e "$tmp/missing" ] && echo yes || echo no)"
exit "$fail"
