# shellcheck shell=bash
# Which panes exist, what runs in them, and what is on their screens.

declare -A attached=()            # socket -> yes|no, recomputed once per scan
declare -A pane_key_cache=()      # paneref -> hook filename stem; see pane_key
poll_registry=""                  # panerefs alive this poll (one registry walk, shared by every consumer)
poll_panes=""                     # the subset running claude (limit latch + resume + rc)
poll_busy=""                      # poll_panes plus grok panes on those sockets (glyphs only)

# A "paneref" is "<socket_path>\t<pane_id>"; address its tmux server with txp.
# cc-run records one registry file per pane (CCAR_PANES_DIR), so the monitor
# follows panes across ANY tmux server — your own socket AND the ccar fallback —
# not just one hardcoded session.
pr_socket() { printf '%s' "${1%%$'\t'*}"; }

pr_pane()   { printf '%s' "${1##*$'\t'}"; }
txp() { local pr="$1"; shift; tmux -S "$(pr_socket "$pr")" "$@"; }  # tmux on paneref's server

pane_alive() { # $1 = paneref: true if the pane still exists on its server
  [ -n "$(txp "$1" display-message -p -t "$(pr_pane "$1")" '#{pane_id}' 2>/dev/null)" ]
}

capture() { txp "$1" capture-pane -p -t "$(pr_pane "$1")" 2>/dev/null; }  # $1 = paneref

# Same screen WITH its colour escapes. Kept separate from capture(): the limit
# regex spans several words and would break if Claude ever recoloured part of the
# phrase, so only the busy check — which needs colour to work at all — pays for it.
capture_ansi() { txp "$1" capture-pane -pe -t "$(pr_pane "$1")" 2>/dev/null; }  # $1 = paneref

hash_of() { printf '%s' "$1" | sha1sum | cut -d' ' -f1; }  # $1 = screen text

socket_attached() { # $1 = socket path; cached for the length of one scan
  local s="$1"
  if [ -z "${attached[$s]:-}" ]; then
    if [ -n "$(tmux -S "$s" list-clients -F '#{client_name}' 2>/dev/null | head -1)" ]; then
      attached[$s]=yes
    else
      attached[$s]=no
    fi
  fi
  [ "${attached[$s]}" = yes ]
}

# Same key convention as register_pane() in lib/ccar-lib.sh and bin/cc-busy-hook, so
# all three derive an identical key from one paneref/socket+pane pair. Cached
# per paneref: the idle poll reads a hook file per pane per chunk, and a
# printf|tr per read would be a fork on the path that is supposed to only
# sleep. The class is tr -c 'A-Za-z0-9._-' '_' , inlined so the fill itself
# doesn't fork either.
cache_pane_key() { # $1 = paneref; fills pane_key_cache in THIS shell
  [ -n "${pane_key_cache[$1]+x}" ] && return 0
  local raw="${1%%$'\t'*}:${1##*$'\t'}" char out="" i
  for ((i = 0; i < ${#raw}; i++)); do
    char="${raw:i:1}"
    case "$char" in
      [A-Za-z0-9._-]) out+="$char" ;;
      *) out+="_" ;;
    esac
  done
  pane_key_cache[$1]="$out"
}

pane_key() { # $1 = paneref
  cache_pane_key "$1"
  printf '%s' "${pane_key_cache[$1]}"
}

foreground_is_claude() { # $1 = paneref
  local cmd c
  cmd="$(txp "$1" display-message -p -t "$(pr_pane "$1")" '#{pane_current_command}' 2>/dev/null)" || return 1
  for c in $CCAR_FOREGROUND_CMDS; do
    [ "$cmd" = "$c" ] && return 0
  done
  return 1
}

# Every live registered pane (panerefs), pruning registry files whose pane died.
registry_panerefs() {
  local f socket session pane dir pr
  [ -d "$CCAR_PANES_DIR" ] || return
  for f in "$CCAR_PANES_DIR"/*; do
    [ -e "$f" ] || continue
    IFS=$'\t' read -r socket session pane dir <"$f" || continue
    pr="$socket"$'\t'"$pane"
    if pane_alive "$pr"; then
      printf '%s\n' "$pr"
    else
      rm -f "$f"   # pane gone -> drop its registry entry
    fi
  done
}

claude_panes() { # $1 = newline-separated panerefs; keeps those whose foreground is claude
  local pr
  while IFS= read -r pr; do
    [ -z "$pr" ] && continue
    foreground_is_claude "$pr" && printf '%s\n' "$pr"   # never inject into a bare shell
  done <<<"$1"
}

# Grok panes on any tmux server that already has a registered pane. They get
# the working glyph (title scrape) but are not latched or resumed — grok is
# not in CCAR_FOREGROUND_CMDS. Discovery rather than a launcher: grok is
# started by hand in the same session the claude wrapper already watches.
grok_panes_on() { # $1 = registry panerefs (used only for their sockets)
  local pr socket pane cmd seen="|" re="${CCAR_GROK_BUSY_TITLE_REGEX-^[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]}"
  [ -n "$re" ] || return 0
  while IFS= read -r pr; do
    [ -z "$pr" ] && continue
    socket="$(pr_socket "$pr")"
    case "$seen" in *"|$socket|"*) continue ;; esac
    seen+="$socket|"
    while IFS=$'\t' read -r pane cmd; do
      [ "$cmd" = grok ] || continue
      printf '%s\n' "$socket"$'\t'"$pane"
    done < <(tmux -S "$socket" list-panes -a -F '#{pane_id}'$'\t''#{pane_current_command}' 2>/dev/null)
  done <<<"$1"
}

busy_watch_panes() { # $1 = registry panerefs: claude + grok, unique
  { claude_panes "$1"; grok_panes_on "$1"; } | awk 'NF && !seen[$0]++'
}

# Answering "which panes are alive and running claude" costs two tmux round-trips
# per registered pane, and scan_panes, rc_check and the idle-exit check each used
# to ask independently — three walks per poll for an answer that cannot change
# within one. Walk once per poll here; every consumer reads the globals.
refresh_poll_panes() {
  poll_registry="$(registry_panerefs)"
  poll_panes="$(claude_panes "$poll_registry")"
  poll_busy="$(busy_watch_panes "$poll_registry")"
}

count() { [ -z "$1" ] && echo 0 || grep -c . <<<"$1"; }
