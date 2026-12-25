# shellcheck shell=bash
# The monitor's own cost, one JSON line per window (CCAR_STATS_SECONDS).

stats_last_ts=0; stats_last_cpu=0; stats_polls=0; stats_frames=0

# Cumulative CPU of the monitor AND every child it has reaped, in 10ms ticks.
# The forks (tmux, grep) are most of the cost, so self-time alone would say the
# monitor is free. Stripping through the last ')' keeps a space in comm from
# shifting the fields.
cpu_ticks() {
  local st; st="$(</proc/$$/stat)"; st="${st#*") "}"
  local -a f; read -ra f <<<"$st"
  echo $(( f[11] + f[12] + f[13] + f[14] ))
}

# One wide event per window answering "what is this costing, and on what". Not a
# counter: the shape (how many panes, how many attached, how many working) is
# what makes a surprising cpu_pct actionable rather than just alarming.
stats_emit() { # $1 = force — close the window even when it is shorter than CCAR_STATS_SECONDS
  local every="${CCAR_STATS_SECONDS:-300}"
  [ "$every" -gt 0 ] 2>/dev/null || return 0
  local now; now=$(date +%s)
  if [ "$stats_last_ts" -eq 0 ]; then stats_last_ts=$now; stats_last_cpu=$(cpu_ticks); return 0; fi
  local wall=$(( now - stats_last_ts ))
  if [ "${1:-}" != force ]; then
    [ "$wall" -ge "$every" ] || return 0
  fi
  # Two closes in the same second have nothing to report and would divide by zero.
  [ "$wall" -gt 0 ] || return 0
  local t; t=$(cpu_ticks)
  local dcpu=$(( t - stats_last_cpu )) pct10 busy=0 bg=0 att=0 k
  pct10=$(( dcpu * 10 / wall ))          # ticks are 10ms, so ticks/second IS percent-of-core
  for k in "${!pane_busy[@]}"; do
    case "${pane_busy[$k]}" in 1) busy=$(( busy + 1 )) ;; bg) bg=$(( bg + 1 )) ;; esac
  done
  for k in "${!attached[@]}";  do [ "${attached[$k]}" = yes ] && att=$(( att + 1 )); done
  printf '{"ts":"%s","window_s":%d,"cpu_ms":%d,"cpu_pct":%d.%d,"polls":%d,"frames":%d,"registered":%d,"claude":%d,"busy":%d,"bg":%d,"servers_attached":%d,"latched":%d,"frozen":%d}\n' \
    "$(date -Is)" "$wall" "$(( dcpu * 10 ))" "$(( pct10 / 10 ))" "$(( pct10 % 10 ))" \
    "$stats_polls" "$stats_frames" "$(count "$poll_registry")" "$(count "$poll_panes")" \
    "$busy" "$bg" "$att" "${#pane_latch[@]}" "$frozen_count" >>"$CCAR_STATS_JSONL"
  stats_last_ts=$now; stats_last_cpu=$t; stats_polls=0; stats_frames=0
  trim_file "$CCAR_STATS_JSONL" "${CCAR_STATS_MAX_BYTES:-262144}"
  trim_file "$CCAR_LOG" "${CCAR_LOG_MAX_BYTES:-1048576}"
}

trim_file() { # $1 = file, $2 = bytes; keeps the newest half, from a whole line on
  [ "$(stat -c%s "$1" 2>/dev/null || echo 0)" -gt "$2" ] || return 0
  tail -c "$(( $2 / 2 ))" "$1" | tail -n +2 >"$1.tmp" 2>/dev/null && mv "$1.tmp" "$1"
}
