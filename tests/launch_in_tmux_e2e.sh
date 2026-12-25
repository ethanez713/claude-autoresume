#!/usr/bin/env bash
# End-to-end: the first `claude` ever run inside the operator's own tmux, with an
# empty state directory. Throwaway tmux server, stub `claude`.
# Run: tests/launch_in_tmux_e2e.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || { bad "$1"; printf '       want: %q\n       got:  %q\n' "$3" "$2"; }; }

tmp="$(mktemp -d)"
sock="$tmp/own.sock"
state="$tmp/state"
monitor_pid() { cat "$state/monitor.pid" 2>/dev/null; }
cleanup() {
  [ -n "$(monitor_pid)" ] && kill "$(monitor_pid)" 2>/dev/null
  tmux -S "$sock" kill-server 2>/dev/null
  systemctl --user stop "ccartest$$.slice" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
server() { tmux -S "$sock" "$@"; }
wait_for() { local i; for ((i = 0; i < 40; i++)); do eval "$1" 2>/dev/null && return 0; sleep 0.2; done; return 1; }

export HOME="$tmp/home"   # no startup files here, so the pane's `claude` stays the stub
mkdir -p "$HOME" "$tmp/bin" "$tmp/a project"
cat >"$tmp/bin/claude" <<'STUB'
#!/usr/bin/env bash
umask >"$PWD/umask"
printf '%s|' "$@" >"$PWD/argv"
read -r _
STUB
chmod +x "$tmp/bin/claude"
export PATH="$tmp/bin:$PATH"
cat >"$tmp/config.sh" <<CONF
source "$repo/config.example.sh"
CCAR_STATE_DIR="$state"
CCAR_PANES_DIR="$state/panes"
CCAR_BUSY_DIR="$state/busy"
CCAR_STATE_JSON="$state/state.json"
CCAR_STATS_JSONL="$state/stats.jsonl"
CCAR_LOG="$state/monitor.log"
CCAR_HOST_TIME_CMD=""
CCAR_POLL_SECONDS=1
CCAR_FREEZE_SLICE="ccartest$$"
CONF
export CCAR_CONFIG="$tmp/config.sh"

server -f /dev/null new-session -d -s own -x 120 -y 30 -c "$tmp/a project" 'bash --norc'
pane="$(server list-panes -t own -F '#{pane_id}')"
server send-keys -t "$pane" "umask 022; '$repo/bin/cc-run' 'fix the bug'" Enter

wait_for '[ -s "$tmp/a project/argv" ]'
eq "claude starts in the same pane, with the mod and the prompt" \
   "$(cat "$tmp/a project/argv" 2>/dev/null)" "--plugin-dir|$repo/mod|fix the bug|"
eq "claude keeps the operator's file mask" "$(cat "$tmp/a project/umask" 2>/dev/null)" "0022"
eq "in no new window" "$(server list-windows -t own | wc -l)" "1"
eq "the pane is registered with its directory" \
   "$(cat "$state"/panes/* 2>/dev/null)" "$sock"$'\t'"own"$'\t'"$pane"$'\t'"$tmp/a project"
eq "the registry is private" "$(stat -c %a "$state" "$state/panes" "$state"/panes/* 2>/dev/null | tr '\n' ' ')" "700 700 600 "
eq "the cancel key is bound" "$(server list-keys -T prefix X 2>/dev/null | grep -c cc-cancel)" "1"
kill -0 "$(monitor_pid)" 2>/dev/null && ok "the monitor is running" || bad "the monitor is running"

"$repo/bin/cc-cancel"
wait_for 'grep -q "cancelled by operator" "$state/monitor.log"' && ok "cc-cancel ends it" || bad "cc-cancel ends it"

server send-keys -t "$pane" Enter
wait_for '[ "$(server display-message -p -t "$pane" "#{pane_current_command}")" = bash ]'
server send-keys -t "$pane" "echo back > back" Enter
wait_for '[ -s "$tmp/a project/back" ]' && ok "quitting claude returns to the shell" || bad "quitting claude returns to the shell"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
