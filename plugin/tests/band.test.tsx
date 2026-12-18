import { expect, mock, test } from 'claude-code/testing'
import type { Engine } from 'claude-code/testing'
import type { On } from 'claude-code'

const BAND = {
  plugin: 'audcap',
  surface: 'terminal',
  component: 'AbovePrompt',
  props: { hasSurvey: false, isCollapsed: false, isWorking: false, maxRows: 10, bodyColumns: 100, scroll: { offset: 0, bodyRows: 10 }, view: {} },
} as const

const REC = (mic: string, micDb: number, device = 'MacBook Pro Microphone') => ({
  recording: true, pid: 1, file: '/Users/me/Documents/audcap/2026-12-18-191502.m4a', elapsed_s: 192,
  mic: { state: mic, device, level_dbfs: micDb },
  sys: { state: 'off', device: 'MacBook Pro Speakers', level_dbfs: -120 },
})

const ok = (stdout: string) => ({ value: { exitCode: 0, stdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false } })

// The world beneath: a pidfile that may exist, and an audcap that answers `status` or isn't there.
function world(on: On) {
  const w = { pid: false, status: { recording: false } as object | null, runs: 0, argvs: [] as string[][], toasts: [] as string[] }
  on('command.register', (_$, e) => ({ value: { command: e.name } }))
  on('ui.toast', (_$, e) => { w.toasts.push(e.text); return { value: undefined } })
  on('session.start', (_$, e) => ({ cwd: e.cwd }))
  on('env.get', () => ({ value: '/t/' }))
  on('fs.exists', (_$, e) => ({ value: w.pid && e.path === '/t/audcap.pid' }))
  on('process.run', (_$, e) => {
    w.runs += 1
    w.argvs.push([...e.argv])
    const cmd = e.argv.slice(1).join(' ')
    // A detached start: the recorder comes up; stop: it goes away and prints its path.
    if (e.argv[0] === '/bin/sh') { w.pid = true; w.status = REC('on', -30); return ok('') }
    if (cmd === 'stop') { w.pid = false; w.status = { recording: false }; return ok('/Users/me/Documents/audcap/2026-12-18-191502.m4a\n') }
    if (cmd === 'mic toggle' || cmd === 'sys toggle') return ok(`${e.argv[1]} off\n`)
    if (w.status === null) throw new Error('spawn audcap ENOENT')
    return { value: { exitCode: 0, stdout: JSON.stringify(w.status), stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  return w
}

async function band($: Engine, bodyColumns = 100) {
  const ui = await $.ui.mount({ ...BAND, props: { ...BAND.props, bodyColumns } })
  const texts = await ui.findAll({ type: 'Text' })
  await ui.unmount()
  return texts.map(t => t.text).join('')
}

// /rec typed at the prompt.
const rec = ($: Engine) => $.command.run({ command: 'rec', args: '', origin: { kind: 'composer' }, presentation: { isFullscreen: true, columns: 100 } })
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
  expect(await band($)).toBe('● REC 03:12  mic ON ··▃▆█ MacBook Pro Microphone  sys OFF ·····  · 2026-12-18-191502.m4a  ■ stop')
  w.status = REC('off', -120)
  await clock.advance(1000)
  expect(await band($)).toMatch(/mic OFF ·▃▆█· /)
  w.pid = false
  await clock.advance(1000)
  expect(await band($)).toBe('')
})

test('five bars, newest right, and the input device name shortened to fit', async ($, on) => {
  const clock = mock.clock(on)
  const w = world(on)
  await start($)
  w.pid = true
  for (const db of [-60, -50, -40, -30, -20, -10, -2]) { w.status = REC('on', db, 'Yeti Nano'); await clock.advance(1000) }
  // Seven samples: only the last five are drawn.
  expect(await band($)).toBe('● REC 03:12  mic ON ▃▅▆▇█ Yeti Nano  sys OFF ·····  · 2026-12-18-191502.m4a  ■ stop')
  // A long name is cut with … to the room left, and nothing else is cut.
  w.status = REC('on', -2, 'Aggregate Device (Yeti Nano + BlackHole 2ch)')
  await clock.advance(1000)
  const long = await band($, 140)
  expect(long).toMatch(/mic ON \S{5} Aggregate Device \(Yeti Nano \+ BlackHole 2ch\)  sys OFF ·····  · 2026-12-18-191502\.m4a  ■ stop$/)
  const cut = await band($, 100)
  expect(cut.length).toBe(100)
  expect(cut).toMatch(/Aggregate Device \(Yeti N[^]*…  sys OFF ·····  · 2026-12-18-191502\.m4a  ■ stop$/)
  // A terminal narrower than the bare row: the name goes first, the rest stays.
  expect(await band($, 60)).toBe('● REC 03:12  mic ON ▅▆▇██  sys OFF ·····  · 2026-12-18-191502.m4a  ■ stop')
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

test('clicking mic or sys in the band toggles it', async ($, on) => {
  const clock = mock.clock(on)
  const w = world(on)
  await start($)
  w.pid = true
  w.status = REC('on', -20)
  await clock.advance(1000)
  const ui = await $.ui.mount(BAND)
  await ui.press({ key: 'mic' })
  await ui.press({ key: 'sys' })
  await ui.unmount()
  expect(w.argvs.filter(a => a[1] !== 'status')).toEqual([['audcap', 'mic', 'toggle'], ['audcap', 'sys', 'toggle']])
})

test('/rec starts a detached recorder when idle, stops it when recording', async ($, on) => {
  const clock = mock.clock(on)
  const w = world(on)
  await start($)
  const started = await rec($)
  expect(started.text).toBe('recording to /Users/me/Documents/audcap/2026-12-18-191502.m4a')
  const sh = w.argvs.find(a => a[0] === '/bin/sh')!
  expect(sh[2]).toMatch(/^\/usr\/bin\/perl -MPOSIX -e 'POSIX::setsid\(\); exec @ARGV' audcap rec <\/dev\/null >\/dev\/null 2>>"\$\{TMPDIR:-\/tmp\/\}audcap\.log" &$/)
  await clock.advance(1000)
  expect(await band($)).toMatch(/^● REC/)
  const stopped = await rec($)
  expect(stopped.text).toBe('saved /Users/me/Documents/audcap/2026-12-18-191502.m4a')
  expect(await band($)).toBe('')
})

test('the stop button stops and toasts the path', async ($, on) => {
  const clock = mock.clock(on)
  const w = world(on)
  await start($)
  w.pid = true
  w.status = REC('on', -20)
  await clock.advance(1000)
  const ui = await $.ui.mount(BAND)
  await ui.press({ key: 'stop' })
  await ui.unmount()
  expect(w.argvs.some(a => a[1] === 'stop')).toBe(true)
  expect(w.toasts).toEqual(['saved /Users/me/Documents/audcap/2026-12-18-191502.m4a'])
})

test('/rec with audcap missing says so', async ($, on) => {
  const w = world(on)
  w.status = null
  await start($)
  expect((await rec($)).text).toMatch(/not on PATH/)
})
