import { expect, mock, test } from 'claude-code/testing'
import type { Engine } from 'claude-code/testing'
import type { On } from 'claude-code'

const T0 = Date.parse('2026-10-28T12:00:00Z')
const HOUR = 3600_000
const CLAIM = '/busy/_tmp_tmux-1000_default__3.mod'

type World = {
  submitted: string[]
  statuses: (string | undefined)[]
  writes: Map<string, string>
  usage: { kind: string; percentUsed: number; resetsAt?: string }[]
  refuseSubmit: boolean
}

// Everything beneath the mod: config read through bash, the pane's tmux
// variables, the claim file, the usage figures and the prompt box.
function world(on: On, resumeText = 'continue'): World {
  const w: World = { submitted: [], statuses: [], writes: new Map(), usage: [], refuseSubmit: false }
  const settings = [resumeText, '30', '95', '2 4 8', '', '/busy', '', 'wrap-up resume'].join('\x1f') + '\x1f'
  mock.env(on, { TMUX: '/tmp/tmux-1000/default,123,0', TMUX_PANE: '%3' })
  on('process.run', (_, e) => {
    const isConfig = e.argv.some(arg => arg.includes('CCAR_RESUME_TEXT'))
    const stdout = isConfig ? settings : ''
    return { value: { exitCode: 0, stdout, stderr: '', isStdoutTruncated: false } }
  })
  on('fs.write', (_, e) => {
    w.writes.set(e.path, e.text)
    return { value: undefined }
  })
  on('session.usage', () => ({
    value: { startedAt: T0, context: {}, rateLimits: w.usage, cost: undefined },
  }))
  on('command.register', () => ({ value: { command: 'autoresume-cancel' } }))
  on('ui.status', (_, e) => {
    w.statuses.push(e.text)
    return { value: undefined }
  })
  on('ui.log', () => ({ value: undefined }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('prompt.submit', (_, e) => {
    if (e.origin.kind === 'plugin') {
      if (w.refuseSubmit) return { drop: 'refused' }
      w.submitted.push(e.text)
    }
    return { text: e.text }
  })
  on('classic.StopFailure', () => ({}))
  on('turn.start', (_, e) => ({ turnId: e.turnId }))
  on('turn.complete', (_, e) => ({ text: e.answer }))
  return w
}

const START = { cwd: '/', surface: 'terminal', isInteractive: true } as const
const at = (ms: number) => new Date(ms).toISOString()
const FIVE_HOUR_SPENT = [{ kind: 'five_hour', percentUsed: 100, resetsAt: at(T0 + HOUR) }]

const WRAP_UP_NOTE =
  '[Usage limit reached; a short grace allowance remains, then this turn is cut off without warning.]'
const NATIVE_ARMED = 'Usage limit reached · set to continue automatically at 12:30am'
const NATIVE_WANTS_ENTER = 'Usage limit has reset · enter to continue'
const NATIVE_CANCELLED = 'The automatic continue at the usage-limit reset was cancelled (/rate-limit-options to wait again).'

let turns = 0

async function startTurn($: Engine, origin: string) {
  const turnId = `turn-${++turns}`
  await $.prompt.submit({ text: 'x', wait: false, origin: { kind: origin } } as never)
  await $.turn.start({ text: 'x', turnId })
  return turnId
}

async function endTurn($: Engine, turnId: string, reason = 'answer') {
  await $.turn.complete({ turnId, reason, answer: 'done' } as never)
}

async function appendRow($: Engine, type: 'user' | 'system', text: string) {
  const isMeta = type === 'user' ? { isMeta: true } : {}
  const message = { type, ...isMeta, content: [{ type: 'text', text }] }
  await $.session.append({ message, door: 'notice', origin: { kind: 'engine' }, uuid: 'u' } as never)
}

test('given a spent five-hour window, when a turn stops on the limit, then the resume is sent only after the reset', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = [{ kind: 'five_hour', percentUsed: 100, resetsAt: at(T0 + 2 * HOUR) }]
  await $.session.start(START)
  expect(w.writes.get(CLAIM)?.startsWith('watch\t')).toBe(true)

  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.settle()
  expect(w.writes.get(CLAIM)?.startsWith('parked\t')).toBe(true)
  expect(w.writes.has('/busy/.activity')).toBe(true)
  expect(w.statuses.at(-1)).toBe('⏳ resume in 2h01m')

  await clock.advance(2 * HOUR)
  expect(w.submitted).toEqual([])
  await clock.advance(60_000)
  expect(w.submitted).toEqual(['continue'])
  expect(w.writes.get(CLAIM)?.startsWith('watch\t')).toBe(true)
  expect(w.statuses.at(-1)).toBeUndefined()
})

test('given both windows spent, when a turn stops on the limit, then the later seven-day reset is the one waited for', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = [
    { kind: 'five_hour', percentUsed: 100, resetsAt: at(T0 + HOUR) },
    { kind: 'seven_day', percentUsed: 97.5, resetsAt: at(T0 + 30 * HOUR) },
  ]
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.settle()
  expect(w.statuses.at(-1)).toBe('⏳ resume in 30h01m')

  await clock.advance(2 * HOUR)
  expect(w.submitted).toEqual([])
})

test('given a pending resume, when the person starts a turn, then no resume is sent', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = [{ kind: 'five_hour', percentUsed: 100, resetsAt: at(T0 + 600_000) }]
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.settle()

  await endTurn($, await startTurn($, 'composer'))
  await clock.advance(HOUR)
  expect(w.submitted).toEqual([])
})

test('given a pending resume, when a background task starts a turn that ends normally, then the resume is still sent', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.settle()

  const turn = await startTurn($, 'task-notification')
  expect(w.writes.get(CLAIM)?.startsWith('watch\t')).toBe(true)
  await endTurn($, turn)
  await clock.settle()
  expect(w.writes.get(CLAIM)?.startsWith('parked\t')).toBe(true)
  await clock.advance(HOUR + 60_000)
  expect(w.submitted).toEqual(['continue'])
})

test('given a background turn still running at the reset, when it ends, then the resume follows it', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.settle()

  const turn = await startTurn($, 'peer')
  await clock.advance(HOUR + 5 * 60_000)
  expect(w.submitted).toEqual([])
  await endTurn($, turn)
  await clock.settle()
  expect(w.submitted).toEqual(['continue'])
})

test('given a turn that wraps up on the allowance, when it ends as a normal answer, then the wrap-up resume is sent at the five-hour reset', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = [{ kind: 'five_hour', percentUsed: 94, resetsAt: at(T0 + HOUR) }]
  await $.session.start(START)
  const turn = await startTurn($, 'composer')
  await appendRow($, 'user', WRAP_UP_NOTE)
  await endTurn($, turn)
  await clock.settle()
  expect(w.writes.get(CLAIM)?.startsWith('parked\t')).toBe(true)

  await clock.advance(HOUR)
  expect(w.submitted).toEqual([])
  await clock.advance(60_000)
  expect(w.submitted).toEqual(['wrap-up resume'])
})

test('given a turn near the limit with no wrap-up note, when it ends as a normal answer, then nothing is resumed', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  await $.session.start(START)
  await endTurn($, await startTurn($, 'composer'))
  await clock.advance(2 * HOUR)
  expect(w.submitted).toEqual([])
})

test('given a wrap-up turn, when the person stops it by hand, then nothing is resumed', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  await $.session.start(START)
  const turn = await startTurn($, 'composer')
  await appendRow($, 'user', WRAP_UP_NOTE)
  await endTurn($, turn, 'aborted')
  await clock.advance(2 * HOUR)
  expect(w.submitted).toEqual([])
})

test('given a typed prompt that itself hits the limit, when its turn ends on the error, then the resume stays pending', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  await $.session.start(START)
  const turn = await startTurn($, 'composer')
  await $.classic.StopFailure({ error: 'rate_limit' })
  await endTurn($, turn, 'error')
  await clock.advance(HOUR + 60_000)
  expect(w.submitted).toEqual(['continue'])
})

test('given native auto-continue armed, when it resumes at the reset, then this mod sends nothing', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await appendRow($, 'system', NATIVE_ARMED)
  await clock.advance(HOUR + 60_000)
  expect(w.submitted).toEqual([])
  await endTurn($, await startTurn($, 'auto-continuation'))
  await clock.advance(HOUR)
  expect(w.submitted).toEqual([])
})

test('given native auto-continue armed, when the wait runs, then the countdown is hidden until native yields', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = [{ kind: 'five_hour', percentUsed: 100, resetsAt: at(T0 + 2 * HOUR) }]
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.settle()
  expect(w.statuses.at(-1)).toBe('⏳ resume in 2h01m')

  await appendRow($, 'system', NATIVE_ARMED)
  expect(w.statuses.at(-1)).toBeUndefined()
  await clock.advance(HOUR)
  expect(w.statuses.at(-1)).toBeUndefined()

  await appendRow($, 'system', 'The automatic continue did not run.')
  await clock.advance(30_000)
  expect(w.statuses.at(-1)).toBe('⏳ resume in 1h00m')
})

test('given native auto-continue armed, when it never fires, then the resume is sent after its lead', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await appendRow($, 'system', NATIVE_ARMED)
  await clock.advance(HOUR + 60_000)
  expect(w.submitted).toEqual([])
  await clock.advance(3 * 60_000)
  expect(w.submitted).toEqual(['continue'])
})

test('given native auto-continue asking for an Enter after a sleep, when the next tick runs, then the resume is sent at once', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await appendRow($, 'system', NATIVE_ARMED)
  await clock.advance(HOUR + 30_000)
  await appendRow($, 'system', NATIVE_WANTS_ENTER)
  await clock.advance(30_000)
  expect(w.submitted).toEqual(['continue'])
})

test('given a pending resume, when the person cancels the native wait, then no resume is sent', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await appendRow($, 'system', NATIVE_ARMED)
  await appendRow($, 'system', NATIVE_CANCELLED)
  await clock.advance(2 * HOUR)
  expect(w.submitted).toEqual([])
})

test('given a refused resume prompt, when the backoff passes, then it is sent again', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  w.usage = FIVE_HOUR_SPENT
  w.refuseSubmit = true
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.advance(HOUR + 60_000)
  expect(w.submitted).toEqual([])
  w.refuseSubmit = false
  await clock.advance(3 * 60_000)
  expect(w.submitted).toEqual(['continue'])
})

test('given no window at the limit, when stops come back to back, then the retry backs off', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  await $.session.start(START)

  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.settle()
  expect(w.statuses.at(-1)).toBe('⏳ retry in 2m')
  await clock.advance(2 * 60_000)
  expect(w.submitted).toEqual(['continue'])

  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.settle()
  expect(w.statuses.at(-1)).toBe('⏳ retry in 4m')
})

test('given other API errors or a subagent stop, when time passes, then nothing is resumed', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'overloaded' })
  await $.classic.StopFailure({ error: 'rate_limit', agent_id: 'a1' })
  await clock.advance(HOUR)
  expect(w.submitted).toEqual([])
  expect(w.writes.get(CLAIM)?.startsWith('watch\t')).toBe(true)
})

test('given a pending resume, when /autoresume-cancel runs, then no resume is sent', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on)
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.settle()

  const ran = await $.command.run({ command: 'autoresume-cancel', args: '' })
  expect(ran.text).toBe('Cancelled the pending resume.')
  await clock.advance(HOUR)
  expect(w.submitted).toEqual([])
})

test('given a resume text with a leading slash, when the window opens, then the slash is dropped', async ($, on) => {
  const clock = mock.clock(on, { now: T0 })
  const w = world(on, '/resume the above workflow')
  await $.session.start(START)
  await $.classic.StopFailure({ error: 'rate_limit' })
  await clock.advance(3 * 60_000)
  expect(w.submitted).toEqual(['resume the above workflow'])
})
