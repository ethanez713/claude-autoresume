# shellcheck shell=bash
# Idle-pane freezing (CCAR_FREEZE_WHEN in config.sh). cc-run launches claude in
# its own systemd --user scope under ccar.slice; the monitor freezes the scope of
# an idle pane nobody can see through the cgroup v2 freezer, and bin/cc-thaw (a
# tmux hook) thaws it the moment a client can see it again.
#
# The freezer, not SIGSTOP: tmux answers a stopped pane process with SIGCONT,
# and the kernel discards SIGTSTP/SIGTTIN/SIGTTOU sent to a pane's orphaned
# process group. Only scopes under ccar.slice are ever written to. A monitor
# thaws every frozen scope there that it has no pane for, so a second one that
# must not touch the first one's sessions (a test) sets CCAR_FREEZE_SLICE.
#
# Sourced by bin/monitor.sh, bin/cc-thaw and bin/cc-run. Everything except
# freeze_launch_prefix and scopes_on_socket is fork-free, so the monitor's
# deep-idle wait may call it.

# True only when the machine has a mains supply and every one is offline. No
# mains supply at all (a desktop, a VM that exposes none) is never "battery".
power_on_battery() {
  local _d _v _mains=0
  for _d in "${CCAR_POWER_SUPPLY_DIR:-/sys/class/power_supply}"/*; do
    _v=""; read -r _v 2>/dev/null <"$_d/type" || true
    [ "$_v" = Mains ] || continue
    _mains=1
    _v=""; read -r _v 2>/dev/null <"$_d/online" || true
    [ "$_v" = 1 ] && return 1
  done
  [ "$_mains" = 1 ]
}

freeze_wanted() {
  case "${CCAR_FREEZE_WHEN:-never}" in
    always)  return 0 ;;
    battery) power_on_battery ;;
    *)       return 1 ;;
  esac
}

# The ccar scope holding $1 or one of its children: a pane launched by cc-run
# inside tmux has the operator's shell as its pane pid and claude as its child.
scope_of_pid() { # $1 = pid, $2 = varname for the scope's cgroup dir ("" when none)
  local _proc="${CCAR_PROC_ROOT:-/proc}" _f _line _kids="" _p _path
  for _f in "$_proc/$1"/task/*/children; do
    _line=""; read -r _line 2>/dev/null <"$_f" || true
    _kids+=" $_line"
  done
  for _p in "$1" $_kids; do
    while IFS= read -r _line; do
      _path="${_line#0::}"
      [ "$_path" != "$_line" ] || continue
      case "$_path" in
        */"${CCAR_FREEZE_SLICE:-ccar}".slice/*.scope)
          printf -v "$2" '%s%s' "${CCAR_CGROUP_ROOT:-/sys/fs/cgroup}" "$_path"
          return 0 ;;
      esac
    done 2>/dev/null <"$_proc/$_p/cgroup"
  done
  printf -v "$2" ''
  return 1
}

scope_frozen() { # $1 = scope dir
  local _v=""
  read -r _v 2>/dev/null <"$1/cgroup.freeze" || true
  [ "$_v" = 1 ]
}

scope_set_frozen() { # $1 = scope dir, $2 = 1 to freeze, 0 to thaw
  [ -w "$1/cgroup.freeze" ] || return 1
  { printf '%s' "$2" >"$1/cgroup.freeze"; } 2>/dev/null
}

frozen_scopes() { # $1 = array varname: every frozen scope under ccar.slice
  local -n _out="$1"
  _out=()
  local _d
  for _d in "${CCAR_CGROUP_ROOT:-/sys/fs/cgroup}/user.slice/user-$UID.slice/user@$UID.service/${CCAR_FREEZE_SLICE:-ccar}.slice"/*.scope; do
    scope_frozen "$_d" && _out+=("$_d")
  done
  return 0
}

# One line per pane on a server: "<pane_id> TAB <scope dir> TAB <1 if seen>".
# Panes outside a ccar scope are left out. Seen means the active window of a
# session with a client attached — on someone's terminal right now.
scopes_on_socket() { # $1 = socket path
  local _pane _pid _act _att _dir
  while IFS=$'\t' read -r _pane _pid _act _att; do
    scope_of_pid "$_pid" _dir || continue
    if [ "$_act" = 1 ] && [ "${_att:-0}" -gt 0 ] 2>/dev/null; then
      printf '%s\t%s\t1\n' "$_pane" "$_dir"
    else
      printf '%s\t%s\t0\n' "$_pane" "$_dir"
    fi
  done < <(tmux -S "$1" list-panes -a -F '#{pane_id}	#{pane_pid}	#{window_active}	#{session_attached}' 2>/dev/null)
}

# The argv cc-run puts in front of claude. Empty — claude runs exactly as it
# always has, just unfreezable — unless freezing is configured and the user
# manager is reachable: a launch must never depend on systemd. env -u drops the
# one variable systemd-run adds, so claude sees the environment it always did.
freeze_launch_prefix() { # $1 = array varname
  local -n _pre="$1"
  _pre=()
  case "${CCAR_FREEZE_WHEN:-never}" in battery|always) ;; *) return 0 ;; esac
  command -v systemd-run >/dev/null 2>&1 || return 0
  [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -S "$XDG_RUNTIME_DIR/systemd/private" ] || return 0
  _pre=(systemd-run --user --scope --quiet --collect --slice="${CCAR_FREEZE_SLICE:-ccar}" -- env -u INVOCATION_ID)
}
