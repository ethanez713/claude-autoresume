#!/usr/bin/env bash
# shellcheck disable=SC2218,SC2034 # stubs replace sourced functions; globals are read by the sourced code
# Idle freeze: power detection, pane -> scope lookup, and the monitor's
# freeze/thaw decisions, against fake /proc, cgroup and power_supply trees.
# Run: tests/freeze_test.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export CCAR_CONFIG="$repo/config.example.sh"
# shellcheck source=/dev/null
source "$repo/bin/monitor.sh"
CCAR_LOG=/dev/null

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
CCAR_PROC_ROOT="$tmp/proc"
CCAR_CGROUP_ROOT="$tmp/cg"
CCAR_POWER_SUPPLY_DIR="$tmp/ps"
CCAR_BUSY_DIR="$tmp/busy"
CANCEL_FILE="$tmp/cancel"
CCAR_FREEZE_IDLE_SECONDS=600
CCAR_SETTLE_SECONDS=0
mkdir -p "$CCAR_BUSY_DIR" "$CCAR_POWER_SUPPLY_DIR"

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$3', want '$2')"; fi; }
yes_() { if "$@"; then echo y; else echo n; fi; }

supply() { # $1 = name, $2 = type, $3 = online ("" = no online file)
  mkdir -p "$CCAR_POWER_SUPPLY_DIR/$1"
  printf '%s\n' "$2" >"$CCAR_POWER_SUPPLY_DIR/$1/type"
  [ -n "$3" ] && printf '%s\n' "$3" >"$CCAR_POWER_SUPPLY_DIR/$1/online"
  return 0
}
slice="$CCAR_CGROUP_ROOT/user.slice/user-$UID.slice/user@$UID.service/ccar.slice"
proc() { # $1 = pid, $2 = cgroup path, $3 = children
  mkdir -p "$CCAR_PROC_ROOT/$1/task/$1"
  printf '0::%s\n' "$2" >"$CCAR_PROC_ROOT/$1/cgroup"
  printf '%s\n' "${3:-}" >"$CCAR_PROC_ROOT/$1/task/$1/children"
}
scope() { # $1 = scope name, $2 = 0|1 frozen
  mkdir -p "$slice/$1"
  printf '%s\n' "${2:-0}" >"$slice/$1/cgroup.freeze"
}
frozen() { local v; read -r v <"$slice/$1/cgroup.freeze"; printf '%s' "$v"; }

echo "power source"
check "no supplies is not battery" n "$(yes_ power_on_battery)"
supply BAT1 Battery ""
check "a battery with no mains supply is not battery" n "$(yes_ power_on_battery)"
supply AC1 Mains 0
check "mains offline is battery" y "$(yes_ power_on_battery)"
supply AC2 Mains 1
check "any mains online is AC" n "$(yes_ power_on_battery)"
rm -rf "${CCAR_POWER_SUPPLY_DIR:?}/AC2"
CCAR_FREEZE_WHEN=battery; check "battery mode on battery wants freezing" y "$(yes_ freeze_wanted)"
CCAR_FREEZE_WHEN=never;   check "never mode never wants freezing" n "$(yes_ freeze_wanted)"
supply AC1 Mains 1
CCAR_FREEZE_WHEN=always;  check "always mode wants freezing on AC" y "$(yes_ freeze_wanted)"
CCAR_FREEZE_WHEN=battery; check "battery mode on AC does not" n "$(yes_ freeze_wanted)"
supply AC1 Mains 0

echo "pane -> scope"
proc 100 "/user.slice/user-$UID.slice/user@$UID.service/ccar.slice/run-u1.scope"
proc 200 "/non-systemd" "201 "
proc 201 "/user.slice/user-$UID.slice/user@$UID.service/ccar.slice/run-u2.scope"
proc 300 "/user.slice/user-$UID.slice/user@$UID.service/app.slice/run-u3.scope"
proc 400 "/non-systemd"
scope_of_pid 100 d; check "pane pid in a ccar scope" "$slice/run-u1.scope" "$d"
scope_of_pid 200 d; check "claude as the shell's child" "$slice/run-u2.scope" "$d"
check "a scope outside ccar.slice is never ours" n "$(yes_ scope_of_pid 300 d)"
check "an unscoped pane has none" n "$(yes_ scope_of_pid 400 d)"
check "a vanished pid has none" n "$(yes_ scope_of_pid 999 d)"

echo "freeze file"
scope run-u1.scope 0
check "fresh scope is live" n "$(yes_ scope_frozen "$slice/run-u1.scope")"
scope_set_frozen "$slice/run-u1.scope" 1
check "freeze writes 1" 1 "$(frozen run-u1.scope)"
scope_set_frozen "$slice/run-u1.scope" 0
check "thaw writes 0" 0 "$(frozen run-u1.scope)"
check "a missing scope cannot be frozen" n "$(yes_ scope_set_frozen "$slice/gone.scope" 1)"

echo "apply_freeze"
sock="$tmp/sock"
pa="$sock"$'\t''%1'
pb="$sock"$'\t''%2'
proc 101 "/user.slice/user-$UID.slice/user@$UID.service/ccar.slice/a.scope"
proc 102 "/user.slice/user-$UID.slice/user@$UID.service/ccar.slice/b.scope"
# The monitor calls these in subshells, so any counter lives in a file.
seen_a=0; seen_b=0; seen_after=""; server_pid=4242
lists="$tmp/lists"; paints="$tmp/paints"
bump() { local n=0; read -r n 2>/dev/null <"$1"; n=$((n + 1)); printf '%s\n' "$n" >"$1"; printf '%s' "$n"; }
tmux() {
  case "$*" in
    *"display-message -p #{pid}"*) [ -n "$server_pid" ] && printf '%s\n' "$server_pid" ;;
    *set-hook*) return 0 ;;
    *list-panes*)
      [ "$(bump "$lists")" -gt 1 ] && [ -n "$seen_after" ] && seen_a=$seen_after
      printf '%%1\t101\t%s\t1\n%%2\t102\t%s\t1\n' "$seen_a" "$seen_b" ;;
  esac
}
screen=steady
capture() { printf '%s' "$screen"; }
hook() { printf '%s\t%s\n' "$2" "$3" >"$CCAR_BUSY_DIR/$(pane_key "$1")"; }
reset() {
  scope a.scope 0; scope b.scope 0
  rm -f "$CCAR_BUSY_DIR"/*
  thaw_hooks_on=(); pane_idle_since=(); pane_busy=()
  poll_registry="$pa"$'\n'"$pb"; poll_panes="$poll_registry"
  pane_busy[$pa]=0; pane_busy[$pb]=0
  seen_a=0; seen_b=0; seen_after=""; server_pid=4242; screen=steady
  rm -f "$lists" "$paints"
  CCAR_FREEZE_WHEN=battery; supply AC1 Mains 0
}
idle_epoch now; clock=$now
idle_epoch() { printf -v "$1" "%s" "$clock"; }   # one second for the whole run
old=$(( now - 700 ))

reset
apply_freeze
check "first sight starts the idle clock, nothing frozen" "0 0" "$(frozen a.scope) $(frozen b.scope)"
check "next due is one threshold from now" "$(( now + 600 ))" "$freeze_next_due"

reset
pane_idle_since[$pa]=$old; pane_idle_since[$pb]=$old
apply_freeze
check "idle past the threshold and unseen: both frozen" "1 1" "$(frozen a.scope) $(frozen b.scope)"
check "frozen count" 2 "$frozen_count"

reset
pane_idle_since[$pa]=$old; pane_idle_since[$pb]=$old
seen_a=1
apply_freeze
check "a pane on screen is never frozen" "0 1" "$(frozen a.scope) $(frozen b.scope)"

reset
scope a.scope 1
pane_idle_since[$pa]=$old
seen_a=1
apply_freeze
check "a frozen pane in view is thawed" 0 "$(frozen a.scope)"

reset
pane_idle_since[$pa]=$old; pane_idle_since[$pb]=$old
pane_busy[$pa]=1; pane_busy[$pb]="bg"
apply_freeze
check "working or background panes stay live" "0 0" "$(frozen a.scope) $(frozen b.scope)"
check "and lose their idle clock" "" "${pane_idle_since[$pa]:-}${pane_idle_since[$pb]:-}"

reset
pane_idle_since[$pa]=$old; pane_busy[$pa]=ask
apply_freeze
check "a pane waiting on a dialog stays live" 0 "$(frozen a.scope)"

reset
pane_idle_since[$pa]=$old; pane_busy[$pa]=limit
apply_freeze
check "a pane parked at the limit stays live" 0 "$(frozen a.scope)"

reset
pane_idle_since[$pa]=$old; pane_idle_since[$pb]=$old
hook "$pa" 0 "$(( now - 100 ))"
apply_freeze
check "a recent hook event restarts the clock" "0 1" "$(frozen a.scope) $(frozen b.scope)"
check "and sets the next due from it" "$(( now - 100 + 600 ))" "$freeze_next_due"

reset
pane_idle_since[$pa]=$old; pane_idle_since[$pb]=$old
capture() { bump "$paints"; }
apply_freeze
capture() { printf '%s' "$screen"; }
check "a repainting screen is not frozen" "0 0" "$(frozen a.scope) $(frozen b.scope)"
check "and is retried a poll later" "$(( now + CCAR_POLL_SECONDS ))" "$freeze_next_due"

reset
pane_idle_since[$pa]=$old
seen_after=1
apply_freeze
check "a pane switched to during the settle is thawed" 0 "$(frozen a.scope)"
check "and not counted" 0 "$frozen_count"

reset
scope a.scope 1; scope b.scope 1
supply AC1 Mains 1
apply_freeze
check "plugging in thaws everything" "0 0" "$(frozen a.scope) $(frozen b.scope)"

reset
scope orphan.scope 1
apply_freeze
check "a frozen scope with no pane is thawed" 0 "$(frozen orphan.scope)"

reset
server_pid=""
scope a.scope 1
pane_idle_since[$pa]=$old; pane_idle_since[$pb]=$old
apply_freeze
check "no thaw hooks: no freezing, and nothing left frozen there" "0 0" "$(frozen a.scope) $(frozen b.scope)"

reset
supply AC1 Mains 1
CCAR_FREEZE_WHEN=always
pane_idle_since[$pa]=$old; pane_idle_since[$pb]=$old
apply_freeze
check "always mode freezes on AC" "1 1" "$(frozen a.scope) $(frozen b.scope)"

echo "the mod's claim on a frozen pane"
reset
poll_busy="$poll_panes"
publish_busy() { :; }
publish_any_busy() { :; }
usage_state() { echo limited; }
dismiss_limit_prompt() { return 1; }
CCAR_MOD_FRESH_SECONDS=180
CCAR_DETECT_REGEX="usage limit reached"
claim="$CCAR_BUSY_DIR/$(pane_key "$pa").mod"
latched() { [ -n "${pane_latch[$pa]:-}" ]; }
screen="a finished answer quoting: Usage limit reached"
printf 'watch\t1\n' >"$claim"; printf 'watch\t1\n' >"$CCAR_BUSY_DIR/$(pane_key "$pb").mod"
pane_idle_since[$pa]=$old; pane_idle_since[$pb]=$old
scan_panes
check "the idle pane is frozen, not latched" "1 n" "$(frozen a.scope) $(yes_ latched)"
touch -d '1 hour ago' "$claim"
scan_panes
check "a frozen mod cannot renew its claim and keeps it" n "$(yes_ latched)"
scope_set_frozen "$slice/a.scope" 0; seen_a=1
scan_panes
check "a thawed mod gets time to renew it" n "$(yes_ latched)"
touch -d '1 hour ago' "$claim"
scan_panes
check "a thawed mod that never renews it loses the pane" y "$(yes_ latched)"

reset
printf 'watch\t1\n' >"$claim"
pane_idle_since[$pa]=$old
scan_panes
check "frozen again before the monitor exits" 1 "$(frozen a.scope)"
touch -d '1 hour ago' "$claim"
thaw_all_frozen "test"
pane_mod=(); pane_frozen_scope=()
check "the next monitor finds the claim fresh" y "$(yes_ mod_owned "$pa")"

reset
pane_latch=(); pane_parked=(); pane_mod=(); pane_frozen_scope=()
printf 'parked\t1\n' >"$claim"; touch -d '1 hour ago' "$claim"
pane_idle_since[$pa]=$old; pane_idle_since[$pb]=$old
scan_panes
check "a session waiting to resume is not frozen when its claim has expired" 0 "$(frozen a.scope)"
pane_latch=(); pane_parked=()
scope a.scope 1; pane_frozen_scope[$pa]="$slice/a.scope"
printf 'parked\t1\n' >"$claim"
scan_panes
check "one found frozen is thawed so it can resume" 0 "$(frozen a.scope)"

echo "thaw before send"
reset
scope a.scope 1
pane_idle_since[$pa]=$old
txp() { printf '101\n'; }
sleep() { :; }
thaw_before_send "$pa"
check "a frozen pane is thawed before keys" 0 "$(frozen a.scope)"
check "its idle clock restarts" y "$(yes_ [ "${pane_idle_since[$pa]}" -ge "$now" ])"
unset -f txp sleep

echo "thaw all"
scope a.scope 1; scope b.scope 1
thaw_all_frozen test
check "everything under ccar.slice thawed" "0 0" "$(frozen a.scope) $(frozen b.scope)"

echo "deep idle wakes for freezing"
tmux() { :; }
act="$CCAR_BUSY_DIR/.activity"; : >"$act"; touch -d '400 seconds ago' "$act"
CCAR_DEEP_IDLE_SCAN_SECONDS=5
CCAR_BUSY_REFRESH_MS=100
poll_registry=""
took() { # runs deep_idle_wait; echoes y when it returned well before the 5s budget
  local t0 t1
  idle_epoch last_scan_epoch; idle_epoch t0
  deep_idle_wait
  idle_epoch t1
  yes_ [ $((t1 - t0)) -le 3 ]
}
idle_epoch now
freeze_power=1; freeze_next_due=$now
check "wakes when a pane comes due" y "$(took)"
freeze_next_due=0
supply AC1 Mains 1; freeze_power=1; CCAR_FREEZE_WHEN=battery
check "wakes when plugged in" y "$(took)"
supply AC1 Mains 0; freeze_power=1
( command sleep 0.4; : >"$CCAR_BUSY_DIR/.focus" ) &
bgp=$!
check "wakes when a pane leaves view" y "$(took)"
wait "$bgp"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
