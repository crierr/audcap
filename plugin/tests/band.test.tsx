import { expect, mock, test } from 'claude-code/testing'
import type { Engine } from 'claude-code/testing'
import type { On } from 'claude-code'

const BAND = {
  plugin: 'audcap',
  surface: 'terminal',
  component: 'AbovePrompt',
  props: { hasSurvey: false, isCollapsed: false, isWorking: false, maxRows: 10, bodyColumns: 100, scroll: { offset: 0, bodyRows: 10 }, view: {} },
} as const

const REC = (mic: string, micDb: number) => ({
  recording: true, pid: 1, file: '/Users/me/Documents/audcap/2026-12-18-191502.m4a', elapsed_s: 192,
  mic: { state: mic, device: 'MacBook Pro Microphone', level_dbfs: micDb },
  sys: { state: 'off', device: 'MacBook Pro Speakers', level_dbfs: -120 },
})

// The world beneath: a pidfile that may exist, and an audcap that answers `status` or isn't there.
function world(on: On) {
  const w = { pid: false, status: { recording: false } as object | null, runs: 0 }
  on('session.start', (_$, e) => ({ cwd: e.cwd }))
  on('env.get', () => ({ value: '/t/' }))
  on('fs.exists', (_$, e) => ({ value: w.pid && e.path === '/t/audcap.pid' }))
  on('process.run', () => {
    w.runs += 1
    if (w.status === null) throw new Error('spawn audcap ENOENT')
    return { value: { exitCode: 0, stdout: JSON.stringify(w.status), stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  return w
}

async function band($: Engine) {
  const ui = await $.ui.mount(BAND)
  const texts = await ui.findAll({ type: 'Text' })
  await ui.unmount()
  return texts.map(t => t.text).join('')
}

const start = ($: Engine) => $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })

test('idle: draws nothing and spawns nothing', async ($, on) => {
  const clock = mock.clock(on)
  const w = world(on)
  await start($)
  const runs = w.runs
  await clock.advance(10_000)
  expect(w.runs).toBe(runs)
  expect(await band($)).toBe('')
})

test('recording: live row, updates on mic off, gone after stop', async ($, on) => {
  const clock = mock.clock(on)
  const w = world(on)
  await start($)
  w.pid = true
  for (const db of [-45, -20, -5]) { w.status = REC('on', db); await clock.advance(1000) }
  expect(await band($)).toBe('● REC 03:12  mic ON ▃▆█  sys OFF ···  · 2026-12-18-191502.m4a')
  w.status = REC('off', -120)
  await clock.advance(1000)
  expect(await band($)).toMatch(/mic OFF ▆█·/)
  w.pid = false
  await clock.advance(1000)
  expect(await band($)).toBe('')
})

test('missing binary: a hint, dropped once installed', async ($, on) => {
  const clock = mock.clock(on)
  const w = world(on)
  w.status = null
  await start($)
  expect(await band($)).toMatch(/install\.sh/)
  w.status = { recording: false }
  await clock.advance(30_000)
  expect(await band($)).toBe('')
})
