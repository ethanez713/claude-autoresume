#!/usr/bin/env bash
# The tests that need no tmux server by default; --e2e adds the ones that start one,
# always on a throwaway socket.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

e2e=0
case "${1:-}" in
  "") ;;
  --e2e) e2e=1 ;;
  *) echo "usage: tests/run.sh [--e2e]" >&2; exit 2 ;;
esac
if [ "$#" -gt 1 ]; then
  echo "usage: tests/run.sh [--e2e]" >&2
  exit 2
fi

needs_tmux() {
  case "$1" in
    *_e2e.sh|busy_format_test.sh|reconstruct_test.sh) return 0 ;;
    *) return 1 ;;
  esac
}

fail=0
ran=0
for path in tests/*_test.sh tests/*_e2e.sh; do
  [ -f "$path" ] || continue
  base="${path#tests/}"
  if needs_tmux "$base"; then
    [ "$e2e" -eq 1 ] || continue
  fi
  ran=$((ran + 1))
  printf '\n== %s\n' "$base"
  bash "$path" || { fail=1; printf 'FAILED %s\n' "$base" >&2; }
done

if [ "$ran" -eq 0 ]; then
  echo "no tests ran" >&2
  exit 1
fi
if [ "$fail" -ne 0 ]; then
  exit 1
fi
