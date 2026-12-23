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

suites=()
for path in tests/*_test.sh tests/*_e2e.sh; do
  if [ "$e2e" -eq 1 ] || ! needs_tmux "${path#tests/}"; then suites+=("$path"); fi
done

# Each suite has its own directories and tmux socket, so they run side by side; a
# suite's output is printed whole when it ends.
run_suite() {
  local out rc=0
  out="$(bash "$1" 2>&1)" || rc=1
  [ "$rc" -eq 0 ] || out+=$'\n'"FAILED ${1#tests/}"
  printf '\n== %s\n%s\n' "${1#tests/}" "$out"
  return "$rc"
}
export -f run_suite
printf '%s\0' "${suites[@]}" | xargs -0 -P 4 -I{} bash -c 'run_suite "$1"' _ {}
