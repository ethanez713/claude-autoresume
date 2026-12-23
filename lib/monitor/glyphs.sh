# shellcheck shell=bash
# Publishing each pane's state to tmux, and animating the working ones.

declare -A pane_busy=()           # paneref -> last @ccar_busy value we published for its window
declare -A pane_kind=()           # paneref -> grok | "" (last @ccar_kind we published)
declare -A socket_any_busy=()     # socket -> last @ccar_any_busy value we published for its server
declare -A pane_busy_snap=()      # paneref -> hash of its last captured screen, for the frozen-pane test
declare -A pane_hook_veto=()      # paneref -> epoch the pane went frozen-and-spinnerless under a hook-set 1
declare -A pane_hook_veto_logged=() # paneref -> 1 once we've logged that pane's stranded flag
declare -A pane_hook_seen=()      # paneref -> hook value last folded into pane_busy ("" = no file)
declare -A pane_sub_seen=()       # paneref -> "0"|"1", the sub signal read alongside pane_hook_seen
busy_frame=0                      # index into CCAR_BUSY_GLYPHS, advanced while any pane is working

# Splice $3 into whatever $2 already says on server $1, in place of the first of
# the tokens $4... it contains — rewriting the token instead of overwriting the
# option keeps any customisation the operator has, whatever this tmux's stock
# format happens to be. Always re-derives from the value as it was BEFORE we ever
# touched it, stashed on first patch: patching our own output is not reversible
# (we can't recognise an older release's blob to strip it), so without the stash
# an upgrade would need the operator to reset the option by hand.
splice_format() { # $1=socket $2=option $3=replacement $4...=tokens it may replace
  local socket="$1" opt="$2" repl="$3"; shift 3
  local origkey="@ccar_orig_$opt" orig cur tok
  orig="$(tmux -S "$socket" show-options -gv "$origkey" 2>/dev/null)"
  if [ -z "$orig" ]; then
    cur="$(tmux -S "$socket" show-options -gv "$opt" 2>/dev/null)" || return 1
    case "$cur" in *@ccar_*)
      tmux -S "$socket" set-option -gu "$opt" 2>/dev/null
      cur="$(tmux -S "$socket" show-options -gv "$opt" 2>/dev/null)"
      log "$opt on $socket carried an older ccar glyph format — reset to this tmux's default before re-patching" ;;
    esac
    orig="$cur"
    tmux -S "$socket" set-option -g "$origkey" "$orig" 2>/dev/null
  fi
  for tok in "$@"; do
    case "$orig" in *"$tok"*)
      tmux -S "$socket" set-option -g "$opt" "${orig//"$tok"/$repl}" 2>/dev/null
      return 0 ;;
    esac
  done
  return 1
}

# The glyph swap has to live on whichever tmux server the operator actually
# attached to, which is theirs as often as it is the ccar fallback — so we patch
# the formats in place rather than shipping them in tmux.conf. Two of them: the
# window list (per-window @ccar_busy), and the terminal title, which is the only
# indicator visible from the taskbar and so tracks the whole server instead
# (@ccar_any_busy). A title nobody pushes to the terminal can't sparkle, so
# set-titles goes on too.
install_busy_format() {
  [ -n "${CCAR_BUSY_REGEX:-}" ] || return 0
  local socket session opt sig
  # What the formats would be spliced from right now. Stored per server so a
  # single show-options tells us whether this server already carries THIS glyph
  # config — the gate has to track the tmux server (where the patch lives), not
  # the monitor process. An in-memory flag could not: a kill-server + rebuild
  # from cc-run/cc-attach does not restart an already-live monitor, so the
  # rebuilt server would start with stock formats while the monitor still
  # believed it had patched, and the working glyph would never show. The rebuild
  # wipes this option along with the format, so a mismatch (or an absent sig)
  # re-applies; a changed CCAR_BUSY_* config after a monitor restart re-applies
  # too, since the sig differs.
  sig="$CCAR_BUSY_NAME_FORMAT"$'\n'"${CCAR_BUSY_TITLE_FORMAT:-}"$'\n'"${CCAR_GROK_IDLE_GLYPH:-}"$'\n'"${CCAR_LIMIT_GLYPH:-}"$'\n'"${CCAR_ASK_GLYPH:-}"$'\n'"${CCAR_BG_JOB_GLYPH:-}"$'\n'"${CCAR_BUSY_GLYPHS:-}"$'\n'"${CCAR_GROK_BUSY_GLYPHS:-}"
  while IFS=$'\t' read -r socket session; do
    [ "$(tmux -S "$socket" show-options -gv @ccar_fmt_sig 2>/dev/null)" = "$sig" ] && continue
    for opt in window-status-format window-status-current-format; do
      splice_format "$socket" "$opt" "$CCAR_BUSY_NAME_FORMAT" '#W' '#{window_name}' \
        || log "$opt on $socket names no window — leaving it alone; the working glyph will not show there"
    done
    if [ -n "${CCAR_BUSY_TITLE_FORMAT:-}" ]; then
      if splice_format "$socket" set-titles-string "$CCAR_BUSY_TITLE_FORMAT" '#T' '#{pane_title}'; then
        if [ "$(tmux -S "$socket" show-options -gv set-titles 2>/dev/null)" != on ]; then
          tmux -S "$socket" set-option -g set-titles on 2>/dev/null
          log "turned set-titles on for $socket so the working glyph reaches the terminal tab"
        fi
      else
        log "set-titles-string on $socket names no pane title — leaving it alone; the taskbar will not show working sessions"
      fi
    fi
    # So no window is ever glyph-less before the first frame tick, and the states
    # the frame loop never touches have their glyph from the start.
    tmux -S "$socket" set-option -g @ccar_spin "$(busy_glyph 0)" \; \
      set-option -g @ccar_grok_spin "$(busy_glyph 0 "${CCAR_GROK_BUSY_GLYPHS:-⠹ ⠼ ⠧ ⠏}")" \; \
      set-option -g @ccar_grok_idle "${CCAR_GROK_IDLE_GLYPH:-🚹}" \; \
      set-option -g @ccar_bg_job "${CCAR_BG_JOB_GLYPH:-✻}" \; \
      set-option -g @ccar_wait "${CCAR_LIMIT_GLYPH:-⧗}" \; \
      set-option -g @ccar_ask "${CCAR_ASK_GLYPH:-❗}" 2>/dev/null
    # Recorded even when a splice above found no anchor: a format that can't be
    # patched must not be retried (and re-logged) every pass. A rebuild clears it
    # with the server; a config change moves the sig, so either re-attempts once.
    tmux -S "$socket" set-option -g @ccar_fmt_sig "$sig" 2>/dev/null
  done < <(live_sessions)
}

publish_busy() { # $1 = paneref
  [ -n "${CCAR_BUSY_REGEX:-}" ] || return 0
  local pr="$1" hook sub limited=0 bg=0 scrape="" frozen="" att=0 busy now veto_age="" ansi shot cmd title pane_pid
  hook="$(read_hook_busy "$pr")"
  sub="$(read_hook_sub "$pr")"
  # What this publish folded in. The idle refresh republishes only when a hook
  # file has moved since — a stale clear leaves the file at 1 while the glyph
  # goes idle, and that must not read as "hook went 1" on every later chunk.
  pane_hook_seen[$pr]="$hook"
  pane_sub_seen[$pr]="$sub"
  [ -n "${pane_parked[$pr]:-}" ] && limited=1
  socket_attached "$(pr_socket "$pr")" && att=1
  cmd="$(txp "$pr" display-message -p -t "$(pr_pane "$pr")" '#{pane_current_command} #{pane_pid}' 2>/dev/null)"
  pane_pid="${cmd##* }"
  cmd="${cmd% *}"
  if [ "$cmd" = grok ]; then
    # Title is cheap (one display-message) and is grok's actual working signal,
    # so we read it even with no client attached — unlike the Claude colour
    # scrape, which is skipped on a walked-away server.
    title="$(txp "$pr" display-message -p -t "$(pr_pane "$pr")" '#{pane_title}' 2>/dev/null)"
    if title_shows_working "$title"; then scrape=1; else scrape=0; fi
    shot="$(hash_of "$title")"
    if [ "$shot" = "${pane_busy_snap[$pr]:-}" ]; then frozen=1; else frozen=0; fi
    pane_busy_snap[$pr]="$shot"
  elif [ "$att" = 1 ]; then
    # One capture per attached Claude pane — it answers both "is the spinner up"
    # and "did anything repaint". An unattached server is still free: nobody can
    # see that window list, so neither question is worth asking.
    ansi="$(capture_ansi "$pr")"
    if screen_shows_working "$ansi"; then scrape=1; else scrape=0; fi
    shot="$(hash_of "$ansi")"
    if [ "$shot" = "${pane_busy_snap[$pr]:-}" ]; then frozen=1; else frozen=0; fi
    pane_busy_snap[$pr]="$shot"
  fi
  # Age a hook flag — a running turn or a running subagent — only while the pane
  # is BOTH frozen and showing no spinner, the one state an Esc-interrupt or a
  # kill -9 leaves behind. Any repaint means the work is alive and resets the
  # clock, so a long tool call (which paints its output where the spinner line
  # would be) can no longer clear a live flag.
  if { [ "$hook" = 1 ] || [ "$sub" = 1 ]; } && [ "$att" = 1 ] && [ "$scrape" = 0 ] && [ "$frozen" = 1 ]; then
    now="$(now_epoch)"
    [ -n "${pane_hook_veto[$pr]:-}" ] || pane_hook_veto[$pr]=$now
    veto_age=$(( now - pane_hook_veto[$pr] ))
  elif [ "$att" = 1 ] || { [ "$hook" != 1 ] && [ "$sub" != 1 ]; }; then
    # Disproven (it repainted or the spinner is up), or every flag has dropped and
    # a stale timer must not survive into the next turn. An unattached pane with a
    # flag still up falls through both: its timer is unobserved, not disproven.
    unset 'pane_hook_veto[$pr]' 'pane_hook_veto_logged[$pr]'
  fi
  [ "$cmd" != grok ] && pane_has_background_job "$pane_pid" && bg=1
  busy="$(decide_busy "$hook" "$scrape" "$frozen" "$veto_age" "$sub" "$limited" "$bg")"
  if [ "$busy" = 0 ] && { [ "$hook" = 1 ] || [ "$sub" = 1 ]; } && [ -n "$veto_age" ] && [ -z "${pane_hook_veto_logged[$pr]:-}" ]; then
    log "pane $pr: hook flag stranded (no Stop/SubagentStop?) — cleared @ccar_busy after ${veto_age}s frozen with no spinner"
    pane_hook_veto_logged[$pr]=1
  fi
  # Re-set every poll rather than only on a change: the option lives on the
  # window, so moving/splitting/renumbering panes can strand a stale value that
  # a change-gated writer would never correct.
  local kind=""
  [ "$cmd" = grok ] && kind=grok
  txp "$pr" set-option -w -t "$(pr_pane "$pr")" @ccar_busy "$busy" \; \
    set-option -w -t "$(pr_pane "$pr")" @ccar_kind "$kind" 2>/dev/null
  [ "${pane_busy[$pr]:-}" = "$busy" ] && [ "${pane_kind[$pr]:-}" = "$kind" ] && return 0
  pane_busy[$pr]="$busy"
  pane_kind[$pr]="$kind"
  txp "$pr" refresh-client -S 2>/dev/null   # repaint now instead of at the next status-interval
}

busy_glyph() { # $1 = frame index (wraps), $2 = glyph list (default CCAR_BUSY_GLYPHS)
  local -a g
  read -ra g <<<"${2-${CCAR_BUSY_GLYPHS:-}}"   # read never globs, so a bare * stays a glyph
  [ "${#g[@]}" -gt 0 ] || return 0
  printf '%s' "${g[$(( $1 % ${#g[@]} ))]}"
}

busy_sockets() { # sockets with a pane in an ANIMATED state AND a client attached.
  # A hook-only flag on an unattached server is correct and free to publish, but
  # nobody is looking at that window list — the socket_attached filter is what
  # keeps the animation loop (spinner set-option + refresh-client every
  # CCAR_BUSY_ANIM_MS) from spending real cost on a walked-away session. limit
  # and bg are static glyphs, so those panes need no frames.
  local p s
  for p in "${!pane_busy[@]}"; do
    case "${pane_busy[$p]}" in 1) ;; *) continue ;; esac
    s="$(pr_socket "$p")"
    socket_attached "$s" && printf '%s\n' "$s"
  done | sort -u
}

# The busiest state on a server, published per server as @ccar_any_busy. The
# terminal title has to ask that question rather than the per-window one: it
# belongs to whichever pane is active, but the taskbar shows it whatever window
# you happen to be looking at, so it speaks for the whole server or it lies.
# Precedence is deliberately not the per-window one: there a limit is exclusive
# truth about one pane, here the question is "is anything still moving", so live
# work outranks a parked pane and the hourglass only reaches the taskbar once
# nothing anywhere is running.
# Never call this from a command substitution — the change-tracking would be
# written in the subshell and thrown away.
publish_any_busy() {
  [ -n "${CCAR_BUSY_TITLE_FORMAT:-}" ] || return 0
  local p s state
  local -A any=()
  local -A rank=([0]=0 [limit]=1 [bg]=2 [1]=3 [ask]=4)
  for p in "${!pane_busy[@]}"; do
    s="$(pr_socket "$p")"; state="${pane_busy[$p]}"
    [ -n "${any[$s]:-}" ] && [ "${rank[${any[$s]}]:-0}" -ge "${rank[$state]:-0}" ] && continue
    any[$s]="$state"
  done
  for s in "${!any[@]}"; do
    [ "${socket_any_busy[$s]:-}" = "${any[$s]}" ] && continue
    socket_any_busy[$s]="${any[$s]}"
    # A working server gets refreshed by the frame loop anyway; this call is what
    # repaints the title of one that has just stopped working.
    tmux -S "$s" set-option -g @ccar_any_busy "${any[$s]}" \; refresh-client -S 2>/dev/null
  done
}

# True when some watched pane is in a state the frame loop animates. Ignores
# attachment: busy_sockets applies that filter, and its sort pipeline forks,
# which the idle path must not pay.
any_animated_mark() {
  local p
  for p in "${!pane_busy[@]}"; do
    case "${pane_busy[$p]}" in 1) return 0 ;; esac
  done
  return 1
}

# True when the idle refresh should publish_busy this pane. Hook files only —
# a capture is the animated refresh's job (frozen/stale clear) and the scan's
# (a hook-less turn: background-task notification, no hook fired).
hook_needs_publish() { # $1 = paneref
  local pr="$1" published hook sub want
  published="${pane_busy[$pr]:-}"
  # The hourglass comes from pane_parked, not from a hook file. Once it is
  # showing, a hook that says 0 or 1 must not drag the pane into a capture
  # every chunk. Until it is showing, one publish catches the glyph up — the
  # scan latches parked after it has already published.
  if [ -n "${pane_parked[$pr]:-}" ]; then
    [ "$published" = limit ] && return 1
    return 0
  fi
  load_hook_busy "$pr" hook
  load_hook_sub "$pr" sub
  if [ -n "${pane_hook_seen[$pr]+x}" ]; then
    # Last publish already folded these files in, including a stale clear that
    # left the file at 1 while the glyph went idle.
    if [ "$hook" != "${pane_hook_seen[$pr]}" ] || [ "$sub" != "${pane_sub_seen[$pr]:-}" ]; then
      return 0
    fi
    return 1
  fi
  # No publish has recorded the files yet. Compare them to the busy value
  # already stored (the scan writes that) so an unchanged idle pane is free.
  want=0
  [ "$hook" = ask ] && want=ask
  [ "$want" = 0 ] && [ "$hook" = 1 ] && want=1
  [ "$want" = 0 ] && [ "$sub" = 1 ] && want="bg"
  [ "$published" != "$want" ]
}

# Main shell, not a substitution: publish_busy writes pane_busy, and a subshell
# would drop that (same reason publish_any_busy must not be called from $()).
refresh_idle_hooks() { # 0 if at least one pane was republished
  local p changed=0
  for p in "${!pane_busy[@]}"; do
    hook_needs_publish "$p" || continue
    publish_busy "$p"
    changed=1
  done
  [ "$changed" = 1 ] || return 1
  publish_any_busy
  return 0
}

sleep_ms() { # $1 = milliseconds. printf -v, so the only fork is sleep itself.
  local sec=$(( $1 / 1000 )) frac
  printf -v frac '%03d' $(( $1 % 1000 ))
  sleep "$sec.$frac"
}

# The poll sleep, spent animating the spinner instead of idling. Claude's own
# glyph cycle is the point — a working session should read the same in the window
# list as it does in the pane. One batched tmux call per server per frame keeps
# that affordable, and @ccar_spin is a SERVER option (not per-window) so the cost
# is per server rather than per working pane.
#
# While nothing is animated this does not touch tmux. It sleeps in
# CCAR_BUSY_REFRESH_MS chunks — the poll is still CCAR_POLL_SECONDS — and reads
# hook files only, calling publish_busy for a pane whose hook state moved (1,
# ask, or a subagent count). A capture per pane per chunk is the cost this path
# avoids. decide_busy's frozen/stale clear still needs that capture, so once a
# pane is animating the refresh goes back to publish_busy on every pane. A
# hook-less turn never changes a hook file; scan_panes's publish_busy is what
# catches it, up to a poll later. Animation off, or no watched pane, is one
# plain sleep.
poll_sleep() {
  local step_ms="${CCAR_BUSY_ANIM_MS:-400}"
  local refresh_ms="${CCAR_BUSY_REFRESH_MS:-2000}"
  if [ "$step_ms" -le 0 ] || [ -z "${CCAR_BUSY_GLYPHS:-}" ] || [ "${#pane_busy[@]}" -eq 0 ]; then
    sleep "$CCAR_POLL_SECONDS"; return
  fi
  # A 0 here would busy-loop the idle chunk. The animated grid already treats
  # it as "every frame" (every < 1 collapses to 1).
  [ "$refresh_ms" -gt 0 ] || refresh_ms=$step_ms
  local budget_ms=$(( CCAR_POLL_SECONDS * 1000 ))
  local elapsed=0 every=$(( refresh_ms / step_ms )) i=0 chunk socks="" p socket
  [ "$every" -gt 0 ] || every=1
  any_animated_mark && socks="$(busy_sockets)"
  while [ "$elapsed" -lt "$budget_ms" ]; do
    if [ -z "$socks" ]; then
      if refresh_idle_hooks; then
        socks=""
        any_animated_mark && socks="$(busy_sockets)"
      fi
      if [ -z "$socks" ]; then
        chunk=$(( budget_ms - elapsed ))
        [ "$chunk" -gt "$refresh_ms" ] && chunk=$refresh_ms
        [ "$chunk" -gt 0 ] || break
        sleep_ms "$chunk"
        elapsed=$(( elapsed + chunk ))
        continue
      fi
      # Hook check just published. This is the frame-0 boundary, so the block
      # below does not capture every pane a second time.
      i=0
    fi
    if [ $(( i % every )) -eq 0 ]; then
      # i == 0 was just published by scan_panes, or by the hook check above.
      [ "$i" -gt 0 ] && for p in "${!pane_busy[@]}"; do publish_busy "$p"; done
      publish_any_busy
      socks=""
      any_animated_mark && socks="$(busy_sockets)"
      if [ -z "$socks" ]; then
        i=0
        continue
      fi
    fi
    # An all-animated poll is an integer number of frames — floor(poll/frame),
    # no short pad. The idle poll is the one that fills CCAR_POLL_SECONDS.
    if [ $(( budget_ms - elapsed )) -lt "$step_ms" ]; then
      break
    fi
    busy_frame=$(( busy_frame + 1 )); stats_frames=$(( stats_frames + 1 ))
    while IFS= read -r socket; do
      [ -n "$socket" ] || continue
      tmux -S "$socket" set-option -g @ccar_spin "$(busy_glyph "$busy_frame")" \; \
        set-option -g @ccar_grok_spin "$(busy_glyph "$busy_frame" "${CCAR_GROK_BUSY_GLYPHS:-⠹ ⠼ ⠧ ⠏}")" \; \
        refresh-client -S 2>/dev/null
    done <<<"$socks"
    sleep_ms "$step_ms"
    elapsed=$(( elapsed + step_ms ))
    i=$(( i + 1 ))
  done
}
