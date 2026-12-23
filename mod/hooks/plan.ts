import type { PromptOrigin, SessionRateLimit } from 'claude-code'

import type { AutoresumeWait } from '../types'

export type Settings = {
  resumeText: string
  wrapUpText: string
  marginMs: number
  limitPct: number
  backoffMinutes: number[]
  hostTimeCmd: string
  busyDir: string
  logPath: string
}

export const DEFAULT_SETTINGS: Settings = {
  resumeText: 'continue',
  wrapUpText:
    'The usage limit has reset. If the work you were wrapping up is unfinished, continue it from where it stopped. If it was finished, say so in one line and stop.',
  marginMs: 30_000,
  limitPct: 95,
  backoffMinutes: [2, 4, 8, 16, 30],
  hostTimeCmd: '',
  busyDir: '',
  logPath: '',
}

// Field order is the printf order in readSettingsScript.
export function parseSettings(stdout: string): Settings {
  const [text, margin, pct, backoff, hostCmd, busyDir, logPath, wrapUp] = stdout.split('\x1f')
  const num = (raw: string | undefined, fallback: number) => {
    const n = Number(raw)
    return raw !== undefined && raw.trim() !== '' && Number.isFinite(n) ? n : fallback
  }
  const steps = (backoff ?? '')
    .split(/\s+/)
    .map(Number)
    .filter(n => Number.isFinite(n) && n > 0)
  return {
    resumeText: text?.trim() ? text : DEFAULT_SETTINGS.resumeText,
    wrapUpText: wrapUp?.trim() ? wrapUp : DEFAULT_SETTINGS.wrapUpText,
    marginMs: num(margin, 30) * 1000,
    limitPct: num(pct, DEFAULT_SETTINGS.limitPct),
    backoffMinutes: steps.length > 0 ? steps : DEFAULT_SETTINGS.backoffMinutes,
    hostTimeCmd: hostCmd ?? '',
    busyDir: busyDir ?? '',
    logPath: logPath ?? '',
  }
}

export const readSettingsScript = [
  'cfg="${CCAR_CONFIG:-$1/config.sh}"',
  '[ -f "$cfg" ] || cfg="$1/config.example.sh"',
  'source "$cfg" >/dev/null 2>&1',
  'printf "%s\\x1f" "${CCAR_RESUME_TEXT:-continue}" "${CCAR_RESET_MARGIN_SECONDS:-30}"' +
    ' "${CCAR_LIMIT_PCT:-95}" "${CCAR_BACKOFF_MINUTES:-2 4 8 16 30}" "${CCAR_HOST_TIME_CMD-}"' +
    ' "${CCAR_BUSY_DIR:-${CCAR_STATE_DIR:-$HOME/.claude/autoresume}/busy}" "${CCAR_LOG-}"' +
    ' "${CCAR_RESUME_WRAPUP_TEXT-}"',
].join('\n')

// The latest reset among the windows at the limit is the one that binds: a
// five-hour reset is no use while the seven-day window is still spent. With
// no such window (a transient 429, or figures that already rolled over) the
// wait backs off by how many limit stops ran back to back. A wrap-up only ever
// runs past the five-hour window, whose figure can still read below limitPct.
export function planWait(
  rateLimits: readonly SessionRateLimit[],
  nowMs: number,
  failures: number,
  settings: Settings,
  isWrapUp = false,
): AutoresumeWait {
  const ending = isWrapUp ? { isWrapUp } : {}
  const resets = rateLimits
    .filter(w => w.percentUsed >= settings.limitPct || (isWrapUp && w.kind === 'five_hour'))
    .map(w => Date.parse(w.resetsAt ?? ''))
    .filter(ms => Number.isFinite(ms) && ms > nowMs)
  if (resets.length > 0) {
    return { targetMs: Math.max(...resets) + settings.marginMs, mode: 'reset', ...ending }
  }
  const steps = settings.backoffMinutes
  const minutes = steps[Math.min(Math.max(failures - 1, 0), steps.length - 1)] ?? 2
  return { targetMs: nowMs + minutes * 60_000, mode: 'backoff', ...ending }
}

const WORK_RESUMING_ORIGINS: ReadonlySet<PromptOrigin['kind']> = new Set([
  'composer',
  'bridge',
  'slack-ping',
  'sdk',
  'auto-continuation',
])

// A person's prompt, or Claude Code's own auto-continue, takes the interrupted
// work back up. A background task or a peer session's message does not.
export function resumesWork(origin: PromptOrigin): boolean {
  return WORK_RESUMING_ORIGINS.has(origin.kind)
}

// The note Claude Code gives the model when a turn runs on the wrap-up
// allowance. Such a turn ends as a normal answer, with no StopFailure.
export function isWrapUpNote(text: string): boolean {
  return /^\s*(<system-reminder>\s*)?\[usage limit reached\b/i.test(text)
}

export type NativeNotice = 'armed' | 'yielded' | 'cancelled'

// Claude Code's own auto-continue, as its transcript notices report it.
export function nativeNotice(text: string): NativeNotice | undefined {
  if (/automatic continue\b.*\bcancelled/i.test(text)) return 'cancelled'
  if (/set to continue automatically/i.test(text)) return 'armed'
  if (/limit has reset\b.*enter to continue|automatic continue (stopped|did not run|was turned off)/i.test(text)) {
    return 'yielded'
  }
  return undefined
}

// A leading slash would make the resume run as a slash command.
export function resumePrompt(text: string): string {
  return text.replace(/^\s*\/+/, '')
}

// Same key the monitor and cc-busy-hook derive: "<socket>:<pane id>" with
// everything outside [A-Za-z0-9._-] folded to "_".
export function paneKey(tmux: string, pane: string): string {
  const socket = tmux.split(',')[0] ?? ''
  return `${socket}:${pane}`.replace(/[^A-Za-z0-9._-]/g, '_')
}

export function formatCountdown(ms: number): string {
  const minutes = Math.max(0, Math.ceil(ms / 60_000))
  const h = Math.floor(minutes / 60)
  return h > 0 ? `${h}h${String(minutes % 60).padStart(2, '0')}m` : `${minutes}m`
}
