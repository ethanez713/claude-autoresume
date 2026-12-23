# shellcheck shell=bash
# The evidence that a pane is working (hook files, its screen, its processes) and
# the one decision made from it.

# Claude Code paints the SAME title glyph (✳) whether it is idle or working, so
# the tmux window name alone cannot tell a burning session from a parked one.
# What does differ is its TUI: while a turn is running it paints its spinner
# glyph at column 1 in the active colour, and a FINISHED turn leaves the same
# shape behind in grey ("✻ Cooked for 24m 49s"). Matching the colour rather than
# the glyph is the whole trick — see CCAR_BUSY_REGEX. We publish the answer as a
# per-window user option and swap the glyph in window-status-format; the pane
# title keeps flowing through untouched, so Claude's own subagent-dispatch moon
# phases still win.
screen_shows_working() { # $1 = screen text WITH colour escapes (capture_ansi)
  [ -n "${CCAR_BUSY_REGEX:-}" ] || return 1   # empty regex => feature off, NOT "grep matches everything"
  [ -n "$1" ] && printf '%s\n' "$1" | grep -a -E -q "$CCAR_BUSY_REGEX"
}

# Grok prefixes #{pane_title} with a braille spinner while a turn runs and drops
# it when idle (unlike Claude, whose title glyph does not change). Matched
# against the title, not a colour scrape — the spinner is the whole signal.
# Default is the 10-frame set captured from live panes; empty regex disables.
title_shows_working() { # $1 = pane title
  local re="${CCAR_GROK_BUSY_TITLE_REGEX-^[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]}"
  [ -n "$re" ] || return 1
  [ -n "$1" ] && printf '%s\n' "$1" | grep -a -E -q "$re"
}

# Primary @ccar_busy signal: the per-pane state bin/cc-busy-hook writes on every
# UserPromptSubmit/Stop/SessionStart/SessionEnd. "0"/"1"/"ask", or "" when there
# is no hook state at all (missing file, unreadable, or garbage) — the caller
# reads "" as "no hook installed for this pane, fall back". Defaults
# CCAR_BUSY_DIR the same way bin/cc-busy-hook does: an existing install.sh never
# overwrites a user's config.sh, so an install from before this knob existed
# has none, and set -u would make an unset reference here an error.
# load_hook_busy writes the caller's variable. The idle poll uses it in the
# main shell; read_hook_busy is that read plus a printf, for $(...) callers.
load_hook_busy() { # $1 = paneref, $2 = varname to set (0|1|ask|"")
  local f state="" val=""
  cache_pane_key "$1"
  f="${CCAR_BUSY_DIR:-$CCAR_STATE_DIR/busy}/${pane_key_cache[$1]}"
  if [ -f "$f" ]; then
    IFS=$'\t' read -r state _ <"$f" 2>/dev/null || true
    case "$state" in
      0|1|ask) val="$state" ;;
    esac
  fi
  printf -v "$2" '%s' "$val"
}

read_hook_busy() { # $1 = paneref; echoes load_hook_busy's value
  local out
  load_hook_busy "$1" out
  printf '%s' "$out"
}

# Second hook signal for the same pane: how many subagents are running, kept by
# bin/cc-busy-hook on SubagentStart/SubagentStop. Echoes "1" while at least one
# is, else "0". The count is what makes "the main agent is idle but its subagents
# are not" a decidable state — the pane's own subagent panel is a TUI element
# with no text worth matching, and it paints a spinner the scrape cannot tell
# apart from a turn of the main agent's own.
load_hook_sub() { # $1 = paneref, $2 = varname to set ("0"|"1")
  local f n="" val=0
  cache_pane_key "$1"
  f="${CCAR_BUSY_DIR:-$CCAR_STATE_DIR/busy}/${pane_key_cache[$1]}.sub"
  if [ -f "$f" ]; then
    IFS=$'\t' read -r n _ <"$f" 2>/dev/null || true
    case "$n" in ''|0|*[!0-9]*) val=0 ;; *) val=1 ;; esac
  fi
  printf -v "$2" '%s' "$val"
}

read_hook_sub() { # $1 = paneref
  local out
  load_hook_sub "$1" out
  printf '%s' "$out"
}

# Pure decision for @ccar_busy, split out of publish_busy so it can be unit
# tested with no tmux involved.
#   $1 hook     = "0" | "1" | ""   (read_hook_busy; "" = no hook state for this pane)
#   $2 scrape   = "0" | "1" | ""   (screen_shows_working; "" = never attempted,
#                                    i.e. no client is attached to this server)
#   $3 frozen   = "0" | "1" | ""   (this pane's screen is byte-identical to the
#                                    previous refresh; "" when unknown)
#   $4 veto_age = seconds the pane has been BOTH frozen and scraping idle while
#                 a hook flag still says 1, or "" if that has not been true yet
#   $5 sub      = "0" | "1"        (read_hook_sub: subagents are running)
#   $6 limited  = "0" | "1"        (this pane is parked at the limit — has pause
#                                    evidence and will be resumed; a bare latch
#                                    without that evidence does NOT count, so an
#                                    idle pane swept into an account-usage latch
#                                    keeps its own glyph)
#   $7 bg       = "0" | "1"        (pane_has_background_job: a grok job or a
#                                    background shell is still alive under the pane)
# Echoes the pane's state: "ask" (a dialog is waiting on the user), "limit"
# (parked until the window resets), "1" (the main agent is running a turn), "bg"
# (idle, while subagents, a grok job, or a background shell it started are still
# running) or "0" (idle).
#
# The signals disagree in every direction, and each is authoritative somewhere:
#
#   ask outranks every other hook signal and the stale-clear below: a dialog is a
#   frozen, spinnerless screen by construction, which is exactly what that clear
#   would read as an interrupted turn.
#
#   limited wins over a stale hook flag but not over a live spinner. A pane
#   parked at the limit is not working whatever its last hook said — a turn cut
#   off mid-flight never fires Stop, so its flag stands there for the whole
#   wait. But once the pane is visibly running again (a spinner on the live
#   screen) it has been resumed and should_resume() will skip it at reset, so
#   the hourglass would lie: the live scrape takes the window back.
#
#   hook=1 outlives the scrape, because the scrape false-negatives constantly:
#   while a tool call runs the pane paints its output instead of the spinner
#   line, so "no spinner" is not evidence of idleness. Only a FROZEN screen is
#   — a live turn repaints (the spinner ticks, the timer counts) and an
#   interrupted one does not. So a hook flag is cleared only after the pane has
#   held still AND shown no spinner for CCAR_BUSY_STALE_SECONDS, which is what
#   an Esc-interrupt or a kill -9 leaves behind. This is the same
#   frozen-means-parked test should_resume() uses on the rate-limit path.
#
#   bg is one state over two signals. The subagent count outranks the scrape,
#   and the stale-clear applies to it: the subagent panel paints a coloured
#   spinner of its own that the scrape cannot tell apart from a turn of the main
#   agent's. Only the count separates "thinking" from "waiting on its agents",
#   and only a hook-set turn of its own takes the window back. Process liveness
#   — a grok MCP job, or a background shell — is immune to that clear. Claude
#   Code backgrounds the work and ends the turn, which fires Stop while the
#   process runs on, and nothing fires when it finishes, so a frozen spinnerless
#   screen cannot disprove it. Every other working signal outranks it.
#
#   scrape=1 outranks process-liveness bg, and it is what carries a pane with no
#   hooks at all: Claude Code fires none when a background-task notification (a
#   finished subagent, a scheduled wake) resumes a session, so the hook can read
#   0 from the last Stop while a turn is genuinely running. Seeing the spinner
#   is proof that something is.
decide_busy() {
  local hook="$1" scrape="$2" frozen="$3" veto_age="$4" sub="${5:-0}" limited="${6:-0}" bg="${7:-0}" stale=0
  # A parked pane keeps the hourglass only while it still looks parked. A live
  # spinner means it was resumed and will not get a continue at reset (should_resume
  # sees it repainting and skips it), so live activity takes the window back. Only
  # the scrape overrides — a stale hook flag from an interrupted turn does not, and
  # an unattached pane (scrape "") has no live signal, so it keeps the parked glyph.
  [ "$limited" = 1 ] && [ "$scrape" != 1 ] && { printf 'limit'; return; }
  [ "$hook" = ask ] && { printf 'ask'; return; }
  # A frozen, spinnerless pane has held still too long for any hook flag on it to
  # still be true. Anything else — a repaint, or nobody attached to look — leaves
  # the flags standing.
  if [ "$frozen" = 1 ] && [ -n "$veto_age" ] && [ "$veto_age" -ge "${CCAR_BUSY_STALE_SECONDS:-20}" ]; then
    stale=1
  fi
  [ "$stale" = 0 ] && [ "$hook" = 1 ] && { printf '1'; return; }
  [ "$stale" = 0 ] && [ "$sub" = 1 ] && { printf 'bg'; return; }
  [ "$scrape" = 1 ] && { printf '1'; return; }
  [ "$bg" = 1 ] && { printf 'bg'; return; }
  printf '0'
}

proc_children() { # $1 = pid, $2 = varname to set. Every thread's children: a job is spawned from a worker thread
  local _f _line _acc=""
  for _f in "${CCAR_PROC_ROOT:-/proc}/$1"/task/*/children; do
    [ -r "$_f" ] || continue
    _line=""
    read -r _line <"$_f" || true
    _acc+=" $_line"
  done
  printf -v "$2" '%s' "$_acc"
}

is_grok_mcp_server() { # $1 = pid
  [ -n "${CCAR_GROK_MCP_CMDLINE:-}" ] || return 1
  local arg
  local -a argv=()
  mapfile -d '' -t argv <"${CCAR_PROC_ROOT:-/proc}/$1/cmdline" 2>/dev/null || return 1
  for arg in "${argv[@]}"; do
    [[ "$arg" == *"$CCAR_GROK_MCP_CMDLINE" ]] && return 0
  done
  return 1
}

# Same snapshot path as a foreground Bash tool. That child is hook=1 for the
# turn, which outranks bg, so it does not have to be excluded here.
is_background_shell() { # $1 = pid
  [ -n "${CCAR_BG_SHELL_CMDLINE:-}" ] || return 1
  local arg
  local -a argv=()
  mapfile -d '' -t argv <"${CCAR_PROC_ROOT:-/proc}/$1/cmdline" 2>/dev/null || return 1
  for arg in "${argv[@]}"; do
    # The snapshot id continues after the configured prefix.
    [[ "$arg" == *"$CCAR_BG_SHELL_CMDLINE"* ]] && return 0
  done
  return 1
}

# True while background work is still alive under the pane: a grok MCP server
# with a job, or a shell Claude started. The server spawns one child per job and
# nothing else for longer than an instant, so "has a child" is "is working". A
# matched shell is the work; its children are the command it is running, so the
# walk stops there. $1 = the pane's process id; $2 is the recursion depth.
pane_has_background_job() {
  [ -n "${1:-}" ] || return 1
  [ -n "${CCAR_GROK_MCP_CMDLINE:-}" ] || [ -n "${CCAR_BG_SHELL_CMDLINE:-}" ] || return 1
  local kids grandkids kid
  proc_children "$1" kids
  for kid in $kids; do
    if is_grok_mcp_server "$kid"; then
      proc_children "$kid" grandkids
      [ -n "${grandkids// }" ] && return 0
    elif is_background_shell "$kid"; then
      return 0
    elif [ "${2:-0}" -lt 2 ]; then
      pane_has_background_job "$kid" $(( ${2:-0} + 1 )) && return 0
    fi
  done
  return 1
}

load_hook_ts() { # $1 = paneref, $2 = varname: raw epoch of the pane's last hook event, or ""
  local _f _s="" _t=""
  cache_pane_key "$1"
  _f="${CCAR_BUSY_DIR:-$CCAR_STATE_DIR/busy}/${pane_key_cache[$1]}"
  [ -f "$_f" ] && { IFS=$'\t' read -r _s _t 2>/dev/null <"$_f" || true; }
  case "$_t" in ''|*[!0-9]*) _t="" ;; esac
  printf -v "$2" '%s' "$_t"
}
