#!/usr/bin/env bash
# The rule cc-status-rows uses to put each window on a status line.
# Run: tests/status_rows_test.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$repo/bin/cc-status-rows"

pass=0; fail=0
is() { if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"
       else fail=$((fail+1)); printf '  FAIL %s (got %s, want %s)\n' "$1" "$3" "$2"; fi; }
rows() { pack_rows "$@" | tr '\n' ' ' | sed 's/ $//'; }

is "given labels that fit line 0, all stay on line 0" \
   "0 0 0" "$(rows 30 100 10 10 10)"
is "given overflow, the rest wrap onto full-width later lines" \
   "0 0 1 1 1" "$(rows 20 30 10 10 10 10 10)"
is "given a line 0 too narrow for any label, the first label starts line 1" \
   "1 1" "$(rows 5 100 10 10)"
is "given a label wider than a whole line, it sits alone on its line" \
   "0 1 2" "$(rows 10 20 10 50 10)"
is "given more lines than tmux allows, the excess piles onto the last line" \
   "0 1 2 3 4 4 4" "$(rows 10 10 10 10 10 10 10 10 10)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
