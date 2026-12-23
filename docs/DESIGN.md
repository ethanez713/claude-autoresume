# claude-autoresume — design

Everything is **100% local**: the only process that touches the network is
`claude` talking to Anthropic. The monitor and the status-line patch make **zero**
network calls — keep it that way.

---

## 1. Goal

Be a drop-in `claude` that survives the account rate limit with nobody watching:
when a limit pauses your session(s), wait until the window resets and resume the
interrupted workflow in place — same conversation, same context, no relaunch.
Work across **multiple projects at once**, and behave **exactly like native
`claude`** for everything that isn't an interactive session launch.

## 2. Architecture (as built)

`claude` is aliased to `bin/cc-run`. **Inside tmux** it execs Claude in the current
pane (no new server, no nesting); **outside tmux** it falls back to building the
private `ccar` server and attaching. Both record the pane in a registry; a single
background monitor watches every registered pane and drives resumes.

```
  your tmux server(s)            ccar fallback server (only if launched w/o tmux)
┌─ session: work ───────────┐  ┌─ socket "ccar", session "cc" ──────────┐
│ pane → claude  @ccar_dir  │  │ window /proj  pane → claude  @ccar_dir  │
└─────────────┬─────────────┘  └─────────────┬──────────────────────────┘
              │ register (socket+pane+dir)    │ register
              ▼                               ▼
       ~/.claude/autoresume/panes/  ◄──reads── bin/monitor.sh
         (one file per pane)                    │ capture-pane (read)
                                                ▲ send-keys (resume)
   bin/monitor.sh also reads ──► ~/.claude/autoresume/state.json
        ▲ writes every render    {resets_at, used_percentage, captured_at}
   ~/.claude/statusline.py (patched: additive, fail-soft)
```

Three design decisions carry the whole thing:

- **Run where you are; private socket only as a fallback.** Inside tmux, Claude
  runs in your own pane (the natural place, no nesting). The isolated `ccar`
  server is built only when you launch from a plain shell with no tmux to host it.
  A per-pane **registry** decouples the monitor from any one server, so it follows
  your Claude panes wherever they live.
- **`used_percentage` is the authoritative limit signal, not pane text.** The
  patched status line writes the five-hour `used_percentage` + `resets_at` to
  `state.json`. The monitor gates detection on that number (account-global, can't
  be faked by on-screen text), and uses `resets_at` for *when* to resume. Pane
  text is only a fallback when `state.json` has no usage data.
- **One monitor resumes every pane.** The limit is account-wide, so when it trips
  the monitor resumes **every** registered claude pane — not just one. Panes are
  keyed to their dir by a `@ccar_dir` tmux window option (also used by the
  fallback's window-per-dir reconnect).

## 3. Components (as built)

- **`~/.claude/statusline.py` patch** (`dump_rate_limits`, fail-soft, backup at
  `statusline.py.bak`). On every render writes `{resets_at, used_percentage,
  captured_at}` from `rate_limits.five_hour` to `$CCAR_STATE_JSON`, atomically,
  `0600` in a `0700` dir. Skips the write when `five_hour` is absent so a fresh
  session can't clobber the last good values with nulls.

- **`bin/cc-run`** (launcher / alias target):
  - **Native passthrough** — execs the real `claude` directly (no tmux) for
    headless `-p/--print`, subcommands (`mcp`, `doctor`, `update`, `auth`, …),
    `--version/--help`, or non-TTY stdin. `exec claude` bypasses the alias via
    `execvp` (a script loads no alias anyway).
  - **In-tmux (`$TMUX` set)** — the common path: derive `socket_path`/`pane_id`
    from `$TMUX`/`$TMUX_PANE`, tag the window `@ccar_dir=$PWD`, register the pane,
    bind the cancel chord on **this** server, ensure the monitor is up, then
    `exec claude [--session-id <uuid>] [args]` in the current pane. `exec` only
    replaces cc-run (a child of your shell), so the pane stays and your prompt
    returns when claude exits. No new window, no attach, **no nesting**.
  - **Out-of-tmux fallback** — if the private session `cc` is already up, a plain
    launch (bare `claude` or `-c`) attaches to it, selecting this directory's
    window when one exists, and opens nothing. A prompt, `--resume`, or any
    other option still gets its own window. With no server, it creates the
    session, opens one window for `$PWD` running `exec claude …`, registers
    that pane, then attaches overriding `TERM` to `$CCAR_OUTER_TERM`.
    (`-c`/`--resume` don't pin `--session-id`, which claude forbids with them.)
  - Both paths share `register_pane` (writes the registry file) and `start_monitor`
    (pidfile-guarded).

- **`bin/monitor.sh`** (single account-wide watcher) — see §4/§5.

- **`mod/`** — a Claude Code mod that every interactive `cc-run` launch loads
  with `--plugin-dir`. It resumes the session it runs in; see §4a.

- **Pane registry** (`$CCAR_PANES_DIR`, default `~/.claude/autoresume/panes/`,
  `0700`) — one `0600` file per Claude pane, tab-separated
  `<socket_path>\t<session>\t<pane_id>\t<dir>`, written atomically by `cc-run`.
  It's the contract between launcher and monitor: the monitor reads it (addressing
  each pane's server by socket *path* with `tmux -S`), so it follows panes across
  your own server and the `ccar` fallback. tmux hooks (`bin/cc-forget-closed`)
  drop a file as its pane closes; the monitor also prunes dead panes on every poll,
  wakes from deep idle when a watched server exits (closing a server's last window
  runs no hook), and exits once none remain (`CCAR_IDLE_EXIT_SECONDS` grace). A
  server that cannot be listed keeps its files. Because it is pruned to the live set, when the server dies with the monitor (reboot,
  `wsl --shutdown`, crash) the registry freezes at the tabs that were open — the
  source for reopening them.

- **`bin/cc-attach`** and reopen-after-a-lost-server — when the `ccar` server is
  gone, `reconstruct_candidates` (in `ccar-lib.sh`) reads the registry for every
  directory whose pane is no longer live anywhere, `tui_multiselect` offers them
  in an arrow-key pick-list, and `rebuild_session` reopens the chosen ones (one
  window each, `claude -c` where a transcript exists). A bare `claude` from a
  plain shell runs the same flow, so `cc-attach` is just the explicit entry point;
  its launch directory joins the list and opens a fresh conversation unless it was
  one of the open tabs or the launch passed `-c`.

- **`bin/cc-cancel`** — `touch`es `$CCAR_STATE_DIR/cancel`. Works two ways: run it
  directly from any shell, or press the bound chord (**your prefix then `X`** —
  backtick + X here), which `cc-run` binds on whichever server hosts the pane. The
  monitor consumes the sentinel and exits; the next `claude` launch restarts it.

- **`tmux.conf`** (loaded via `-f` only on the **fallback** `ccar` socket) —
  sources the user's `~/.tmux.conf` (keeps their prefix/mouse/keys), then fixes the
  terminal caps that garble Claude's TUI (`default-terminal tmux-256color`,
  `terminal-features ",*:RGB"`), bumps history, and forwards Claude's title to the
  terminal tab (`set-titles on` / `set-titles-string '#T'`). For the in-tmux path
  the same caps must live in the user's own `~/.tmux.conf` (their server renders
  Claude).

- **`config.sh`** (from `config.example.sh`, gitignored) — all tunables.

## 4. Detection: per-pane latch + evidence-gated resume

Detection is a **per-pane latch**, not a point-in-time text match. The monitor
separates the two questions that used to be conflated — *"did this pane hit the
limit?"* (answered eagerly, latched) and *"is it still paused right now?"*
(answered at reset time, from evidence) — so a false positive and a false
negative are guarded independently.

**Latching** (every poll, and every ~10s during a wait), per claude pane
(`pane_current_command ∈ CCAR_FOREGROUND_CMDS`):

```
latch := seen   if we answered its rate-limit choice prompt, or the pause
                message is anywhere on its FULL visible screen
      |  usage  if the account usage signal reads limited and the pane
                showed nothing itself (limit is account-wide)
snap  := hash of the screen when the pane last looked paused (a snapshot
         taken without text evidence is provisional until two consecutive
         scans agree — a latch can fire while a pane is still painting)
```

**Usage signal validity.** The status line only writes `state.json` while a
session renders it, so the file goes stale exactly when everything is paused
(that staleness once kept re-triggering detection in a 5s busy-loop after the
window had already reset). A reading is interpreted only inside its window:

```
limited — used ≥ CCAR_LIMIT_PCT and its own resets_at is still in the future
clear   — used < CCAR_LIMIT_PCT and captured within CCAR_USAGE_FRESH_SECONDS
unknown — anything else (missing/unpatched/stale) → per-pane evidence only
```

`clear` vetoes both the text latch and the choice-prompt answer — that is what
stops a conversation merely *displaying* the limit phrase (or quoting the menu)
from triggering key injection. `limited` latches every claude pane.

**Resume gate** (at reset time, per latched pane). Resume when:
- the pause message is on the visible screen **and** the screen is static
  (double-capture `CCAR_SETTLE_SECONDS` apart — a paused TUI is frozen, active
  work repaints every second); or
- the screen is byte-identical to the pause snapshot; a `usage`-only latch
  additionally needs the message within `CCAR_DETECT_HISTORY_LINES` of recent
  history, so an idle pane that was never interrupted is not injected.

Anything else means the pane changed since it paused (user typed, resumed by
hand) — skip it rather than inject into work we can't see.

Why this shape (all learned from live limits):
- **The old post-wait confirmation was bottom-anchored to the last 15 non-blank
  lines and a todo checklist pushed the pause message above it** — the monitor
  skipped genuinely paused panes ("resumed by hand?") every 5s for hours. The
  latch + full-screen/history matching fixes that class of miss; the frozen-
  screen check replaces the brittle text re-find as the "still paused" test.
- **Usage gate kills false positives** — but only while the reading is valid;
  trusting a stale ≥95 re-triggered detection forever, and a fresh sub-limit
  reading is the veto that lets dev sessions *about* this project display the
  pause phrase safely.
- **The latch is the resume set.** A pane opened during the wait never latches
  (no evidence), so it is never injected; a latched pane that died is dropped.
  Latches live in memory only — a restarted monitor re-derives them from the
  pause screens, which stay painted until something is sent to the pane.

## 4a. Mod-owned panes

Inside the session, the limit needs no inference. The mod (`mod/hooks/register.ts`)
reads the reset from the session's rate-limit figures and resumes with
`$.prompt.submit`: a real prompt, not keystrokes, so §4's frozen-screen gate and §5's
clear-the-box step don't apply.

- **Latch.** Two endings owe a resume: `StopFailure` with `error: rate_limit`, and a turn
  that ran on Claude Code's wrap-up allowance. The second ends as a normal answer, so its
  only trace is the note the engine gives the model, seen through `session.append`. Its
  work may be finished, so it gets `CCAR_RESUME_WRAPUP_TEXT` instead of a bare "continue".
- **Drop.** Only what picks the work back up drops the wait: a person's prompt, Claude
  Code's own auto-continue, a turn stopped by hand, `/autoresume-cancel`, or cancelling
  the native wait. A turn started by a background task, a schedule or a peer session
  pauses the wait and leaves it owed.
- **Native auto-continue stays on, and goes first.** With `autoContinueAtUsageLimit` off,
  Claude Code opens a blocking options menu instead. It does not cover wrap-up endings, a
  reset over 24 h away, or a machine that slept through the reset (it asks for an Enter).
  Once its notice says it is armed, the mod gives it two awake minutes past the reset, and
  resumes at once if it asks for the Enter. Its notices are matched by wording; if that
  drifts, the mod just stops waiting for it.

- **Wait.** The latest `resetsAt` among windows at `CCAR_LIMIT_PCT` or above, plus
  `CCAR_RESET_MARGIN_SECONDS`, binds: a spent seven-day window outranks a five-hour
  reset. With no such window, back off by `CCAR_BACKOFF_MINUTES` per consecutive
  limit stop; an answered turn resets the count. "Now" is corrected by
  `CCAR_HOST_TIME_CMD` as in §5, re-read when a 30 s tick arrives over 90 s late.
- **Config.** The mod sources `config.sh` (or `config.example.sh`) through bash, so the
  two halves share one set of tunables.
- **Handoff contract.** The mod writes `$CCAR_BUSY_DIR/<pane key>.mod`, holding
  `watch|parked<TAB><epoch>`, every 60 s. It stamps `.activity` when the state changes,
  and removes the file at session end. While the file is younger than
  `CCAR_MOD_FRESH_SECONDS` (time the machine slept not counted), the monitor neither latches nor resumes that pane. It still
  answers the limit choice dialog, and takes the hourglass from `parked`. A stale or
  missing file returns the pane to §4, so a session without the mod is still covered.

The monitor keeps what a mod can't reach. Mods have no API for the choice dialog or the
Remote Control footer. Grok panes run no Claude process. And the glyphs and the
terminal title are a view across every pane on a server.

## 5. Wait logic (`compute_wait`) + sleep/wake safety

Priority:
1. **`state.json:resets_at`** present:
   - future → `target = resets_at + CCAR_RESET_MARGIN_SECONDS`;
   - already passed, first try (`backoff_idx==0`) → **resume now** (slept through
     the reset — window is open);
   - passed and already retried → **backoff** (don't busy-resume a stale ts).
2. Else parse a clock time off the pane (timezone-aware if the message carries
   one, e.g. `(America/New_York)`) → next future epoch.
3. Else **backoff**: `CCAR_BACKOFF_MINUTES` (2,4,8,16,30), hold at 30.

**Sleep/wake.** Any target beyond `now + CCAR_MAX_WAIT_SECONDS` (6h, longer than a
session window) is collapsed to an immediate resume, so a stale/rolled-over time
can't strand a session ~24h. `wait_until` waits on the absolute epoch and re-reads
the wall clock every ~10s, so a suspend that overshoots the target fires within
~10s of wake (and logs the clock jump). A full WSL teardown kills tmux+monitor and
is out of scope for an in-tmux mechanism.

**Clock reconciliation.** Re-reading the wall clock only helps if the clock is
*right*: on WSL2 the guest clock can freeze in the past across a host sleep and
re-sync lazily, so `date +%s` reads BEHIND true wall time after a resume —
inflating every `target - now` and painting a wrong countdown. The monitor
therefore reconciles its notion of "now" against an external true-time source
(`CCAR_HOST_TIME_CMD`, the Windows host clock by default — local, no network) and
carries the difference as `clock_offset`, added to every `date +%s` via
`now_epoch`. It does **not** touch the system clock (that needs root); correcting
only "now" suffices because `resets_at` is an absolute server epoch. Cadence is
rate-limited per-interaction: every poll/wait pass calls `reconcile_clock`, but it
only re-queries the host once per `CCAR_CLOCK_RESYNC_SECONDS` (10m) of RAW elapsed
time — except a detected suspend jump in `wait_until` forces an immediate
re-query, since that is exactly when the guest clock has likely jumped. Set
`CCAR_HOST_TIME_CMD=""` to disable (offset stays 0 ≡ plain `date`), e.g. on native
Linux where `systemd-timesyncd` already keeps the clock honest.

**Window list.** The status bar grows to as many lines as the window list needs
(tmux caps it at 5), so no window hides behind the `<` `>` truncation markers;
a list that fits one line leaves the server's own status options alone. tmux
hooks re-run `bin/cc-status-rows` when windows open, close or rename and when a
client attaches or resizes.

**Countdown.** `status-right` shows `⏳ resume HH:MM (in Xm)` (reset path) or
`⏳ retry in Xm` (backoff), cleared on resume/cancel.

After the wait, each latched pane goes through the resume gate (§4), then
`send_resume` (optional `CCAR_RESUME_PREKEYS`, **clear the input** via
`CCAR_RESUME_CLEAR`, then literal `CCAR_RESUME_TEXT`, then Enter); the grace
re-check keeps the latch and escalates backoff for any pane whose screen still
shows the pause message.

**Why clear first (learned from a multi-pane resume).** The same `send_resume`
went to four panes; three submitted `continue the above workflow`, but one
submitted `/resume the above workflow` — Claude ran it as a slash command and it
failed. The config text is slash-free, so the slash came from *that pane's input
state*: residual content (a stale `/resume`) plus the leading chars of our send
being dropped while the TUI was mid-render. `send_resume` now clears the input box
before typing and strips any leading slash, so the submitted line is always the
plain resume prompt regardless of what was sitting in the box.

## 6. Native compatibility

The alias is transparent: non-interactive `claude` (print mode, subcommands,
version/help, piped stdin) behaves exactly like the real CLI (§3 passthrough).
Multiple concurrent projects each get their own window; `--continue`/`--resume`
are honored per-dir. Plain `claude` always starts a fresh conversation, like
native.

## 7. Security / governance (non-negotiable)

- **100% local.** Monitor + status-line patch make no network calls. Only `claude`
  egresses, to Anthropic. No telemetry, no third-party services.
- **No third-party code/deps.** bash + system tmux + python **stdlib** only.
- **send-keys safety:** only ever send the configured resume sequence, only to
  panes whose `pane_current_command` is claude/node — never inject into a shell.
- **Fail-soft status-line patch:** wrapped in try/except; can never break or slow
  the global status bar; original backed up.
- **File hygiene:** state dir `0700`, files `0600`; everything runtime is
  gitignored / outside the repo. Log events, not screen contents.
- **No silent installs.** tmux presence is checked and reported; operator installs.

## 8a. Remote-control watchdog (opt-in, `CCAR_RC_ENABLE`)

**Deliberately scoped to what Claude Code does NOT do for itself.** Two of its
built-ins already cover the obvious cases and are not reimplemented here:
`remoteControlAtStartup` connects every new session (including panes resumed by
§4), and the bridge rebuilds its own transport after a sleep or a network blip.
The residue is the state *after* that internal recovery is exhausted — the footer
badge reads `/rc failed` and the documented remedy is to run `/remote-control`
again **by hand**. That manual step is all this automates.

The badge is the only observable surface of the bridge: it renders in-memory CLI
state (`replBridge*`) that is not persisted to any file and is absent from the
status-line JSON, so scraping it is all there is — but it must be read by *state*,
not by the bare `/rc` substring. Claude Code's own selector paints `/rc active`
(collapsing to a bare `/rc` after a few views) when up, `/rc reconnecting` /
`/rc connecting…` while it self-heals, `/rc failed` once dead, and *no badge at
all* when the bridge is outbound-only, disabled, or the pane is under Claude
Code's 60-column cutoff. Matching `/rc` as a substring would both miss real
failures (their label still contains `/rc`) and fire on benign absence.

Read-only evidence, per pane, once every `CCAR_RC_CHECK_SECONDS`:

- **state** — `rc_state` classifies the chrome *below* the input box only
  (`rc_footer`, so a conversation that merely mentions `/rc failed` can't trip
  it) as `failed` / `transient` / `connected` / `none`, testing
  `CCAR_RC_FAILED_REGEX` and `CCAR_RC_TRANSIENT_REGEX` before
  `CCAR_RC_ACTIVE_REGEX` (every label contains the `/rc` token). Only `failed`
  arms an episode; the rest leave the pane strictly alone.
- **width** — panes under `CCAR_RC_MIN_WIDTH` are skipped: Claude Code *hides*
  the badge below 60 columns, so absence there means nothing.
- **grace** — the failed state must persist `CCAR_RC_GRACE_SECONDS` first, so a
  failed→reconnecting flap resolves on its own before we type anything.
- **idle** — an input box present and **empty** (`rc_input_ready`; note Claude
  Code pads an empty input line with U+00A0, which `[[:space:]]` does not match —
  `rc_tail` normalises it), plus a screen byte-identical `CCAR_SETTLE_SECONDS`
  apart. A session mid-turn repaints its elapsed-time counter every second, so a
  settled screen is the proof that nothing is running and nothing is half-typed.
  Not idle ⇒ retry in `CCAR_RC_BUSY_RETRY_SECONDS` **without** consuming a
  backoff step.
- **no rate-limit UI** — `rc_check` returns early while anything is latched, and
  re-checks the pause message/choice menu to close the one-poll race.

The send types the command, presses Enter, then **reads the input box back**:
a slash command opens Claude Code's completion popup where the first Enter
accepts a completion instead of submitting, so a second Enter goes only if what's
sitting there is still a prefix of our own command (`rc_residue_is_ours`).
Anything else is cleared and abandoned — the pane is never left holding a
half-typed or mis-completed command. Failures back off per pane
(`CCAR_RC_BACKOFF_MINUTES`, holding at the longest interval rather than giving
up); the bridge leaving the failed state resets the episode.

Tests: `tests/rc_watchdog_test.sh` (helpers, no tmux) and
`tests/rc_watchdog_e2e.sh` (drives `rc_check` against scratch tmux panes painted
with failed / connected / reconnecting / repainting footers; asserts only the
failed idle pane is typed into).

## 8b. Idle freeze (`CCAR_FREEZE_WHEN`)

An idle Claude session is not idle to the CPU: it wakes ~165 times a second and
burns ~1.5% of a core. With freezing on, the monitor freezes an idle session
nobody can see, and it costs nothing until someone looks at it again. The success
criterion is that you cannot tell: every path that needs a live session thaws it
first.

**Mechanism.** `cc-run` launches claude in its own systemd `--user` scope under
`ccar.slice` (`freeze_launch_prefix` in `bin/ccar-freeze.sh`); the monitor
writes that scope's cgroup v2 `cgroup.freeze`. Signals cannot do this, which is
why the scope exists at all: tmux answers a stopped pane process with `SIGCONT`,
and the kernel discards `SIGTSTP`/`SIGTTIN`/`SIGTTOU` sent to a pane's orphaned
process group. The freezer is invisible to tmux and to the process. Only scopes
under `ccar.slice` are ever written. No reachable user manager means no scope and
an unchanged launch; such a pane is simply never frozen.

**Freeze** (`apply_freeze`, at the end of every scan) when all hold:

- freezing applies: `battery` = every mains supply offline. A frozen session
  cannot receive Remote Control messages, so on AC nothing is frozen.
- the pane published `0` (not working, `bg`, `ask` or `limit`) for
  `CCAR_FREEZE_IDLE_SECONDS`, counted from the later of the monitor first seeing
  it idle and its last hook event;
- no attached client shows its window;
- its screen holds still across `CCAR_SETTLE_SECONDS`. A turn no hook announced
  reads as idle on an unattached server; repainting is the tell.
- the server carries the thaw hooks (`ensure_thaw_hooks` installs them first).

**Thaw** — each path exists so a frozen pane is never observable:

- **view** — `bin/cc-thaw`, a tmux hook on `client-attached`,
  `client-session-changed`, `session-window-changed` and `window-pane-changed`,
  thaws every pane a client can now see, before input typed into it is read. The
  monitor re-checks visibility right after freezing, closing the race with a
  switch made during the settle.
- **keys** — `thaw_before_send` runs before every send-keys the monitor makes
  (resume, the limit menu, `/remote-control`).
- **power** — plugging in thaws everything on the next scan; deep idle wakes for
  a power flip, a pane coming due, and `.focus` (stamped by every `cc-thaw`).
- **exit** — the monitor thaws everything when it exits.
- **closed pane** — a frozen process cannot act on the SIGHUP of its pane
  closing; `cc-thaw exits` and every scan thaw a frozen scope with no live pane.

Tests: `tests/freeze_test.sh` (decisions against fake `/proc`, cgroup and
power-supply trees) and `tests/freeze_e2e.sh` (real scopes, a real attached tmux
client and the real hooks).
