#!/usr/bin/env bash
# Unit tests for the launcher's helpers: which invocations reach the native
# CLI, which ones a window that is already open can satisfy, how a pane's published state reads, and starting the
# one monitor. Run: tests/launch_join_test.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$repo/lib/ccar-lib.sh"

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || { bad "$1"; printf '       want: %q\n       got:  %q\n' "$3" "$2"; }; }
yes() { wants_rejoin "${@:2}" && ok "$1" || bad "$1"; }
no()  { wants_rejoin "${@:2}" && bad "$1" || ok "$1"; }

echo "is_passthrough"
native() { local label="$1"; shift; [ "$(on_a_terminal "$@")" = native ] && ok "$label" || bad "$label"; }
wrapped() { local label="$1"; shift; [ "$(on_a_terminal "$@")" = wrapped ] && ok "$label" || bad "$label"; }
on_a_terminal() { # runs the check on a pty, as an interactive shell would
  script -qec "bash -c 'source \"\$0\"; is_passthrough \"\$@\" && echo native || echo wrapped' $(printf '%q ' "$repo/lib/ccar-lib.sh" "$@")" /dev/null </dev/null | tr -d '\r\n'
}
wrapped "a bare launch"
wrapped "a prompt"                              "fix the bug"
wrapped "an option's value is not a subcommand" --model opus
wrapped "a prompt after --"                     -- doctor
native  "a subcommand"                          mcp list
native  "a subcommand after an option"          --debug doctor
native  "print mode"                            -p hi
native  "print mode after another option's value" --model opus -p hi
native  "print mode after the prompt"           "fix the bug" --print
native  "a background session"                  --bg "fix the bug"
is_passthrough "fix the bug" </dev/null && ok "piped stdin" || bad "piped stdin"

echo
echo "wants_rejoin"
yes "a bare launch takes you back to the window"
yes "so does --continue"           --continue
yes "and its short form"           -c
no  "a prompt has to go somewhere new"        "fix the bug"
no  "--resume wants the session picker"       --resume
no  "and its short form"                      -r
no  "any other option is a new session"       --model opus
no  "a prompt alongside --continue"           -c "fix the bug"

echo
echo "busy_label"
eq "a running turn"        "$(busy_label 1)"     "working"
eq "background work"      "$(busy_label bg)"    "idle, background work still running"
eq "a dialog awaiting you" "$(busy_label ask)"     "waiting for your answer"
eq "parked at the limit"   "$(busy_label limit)" "parked at the rate limit"
eq "nothing happening"     "$(busy_label 0)"     "idle"
eq "a window the monitor has never published for" "$(busy_label '')" "idle"

echo
echo "monitor_alive"
# A live process whose argv names monitor.sh is the monitor; one that does not,
# even when alive, is a recycled pid the pidfile must not be trusted for. exec -a
# forges each argv[0] without needing a real monitor.sh on disk.
bash -c 'exec -a /x/monitor.sh sleep 60' & mine=$!
bash -c 'exec -a /x/sleeper   sleep 60' & other=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ -n "$(tr '\0' ' ' </proc/$mine/cmdline 2>/dev/null)" ] &&
  [ -n "$(tr '\0' ' ' </proc/$other/cmdline 2>/dev/null)" ] && break
done
monitor_alive "$mine"  && ok "a live monitor.sh process is the monitor" || bad "a live monitor.sh process is the monitor"
monitor_alive "$other" && bad "a foreign live pid is not the monitor (pid recycling)" || ok "a foreign live pid is not the monitor (pid recycling)"
kill "$mine" "$other" 2>/dev/null; wait "$mine" "$other" 2>/dev/null
monitor_alive "$mine" && bad "a dead pid is not the monitor" || ok "a dead pid is not the monitor"
monitor_alive ""      && bad "an empty pidfile is not the monitor" || ok "an empty pidfile is not the monitor"

echo
echo "start_monitor"
tree="$(mktemp -d)"
trap 'pkill -f "^bash $tree/bin/monitor.sh"; rm -rf "$tree"' EXIT
mkdir -p "$tree/bin" "$tree/state"
printf '#!/usr/bin/env bash\nwhile :; do sleep 1; done\n' >"$tree/bin/monitor.sh"
chmod +x "$tree/bin/monitor.sh"
here="$tree"; CCAR_STATE_DIR="$tree/state"; CCAR_LOG=/dev/null; CCAR_CONFIG=/dev/null
running() { pgrep -fc "^bash $tree/bin/monitor.sh"; }
touch "$tree/state/cancel"
( set -euo pipefail; start_monitor >/dev/null ); eq "the first launch ever, with no pidfile, survives set -e" "$?" "0"
sleep 0.3
eq "and starts a monitor" "$(running)" "1"
[ -e "$tree/state/cancel" ] && bad "a stale cancel is dropped" || ok "a stale cancel is dropped"
start_monitor >/dev/null
eq "a second launch reuses it" "$(running)" "1"
pkill -f "^bash $tree/bin/monitor.sh"; sleep 0.3
printf '#!/usr/bin/env bash\necho $$ >>"%s/started"\nexec -a "bash %s/bin/monitor.sh" sleep 60\n' "$tree" "$tree" >"$tree/bin/monitor.sh"
extra=0
for _ in {1..15}; do
  : >"$tree/started"
  for _ in {1..6}; do ( start_monitor >/dev/null ) & done; wait
  for _ in {1..50}; do [ -s "$tree/started" ] && break; sleep 0.02; done
  extra=$(( extra + $(wc -l <"$tree/started") - 1 ))
  pkill -f "^bash $tree/bin/monitor.sh"
done
eq "six launches at once start one monitor, every time" "$extra" "0"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
