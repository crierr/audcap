import { expect, mock, test } from 'claude-code/testing'
import type { Engine, MockClock } from 'claude-code/testing'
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
  transcript: undefined as object | undefined, // as from a recorder without transcription
})
const TXT = '/Users/me/Documents/audcap/2026-12-18-191502.txt'
const transcript = (state: string, file: string | null = TXT, error: string | null = null) => ({ state, language: 'ko-KR', file, error })

const ok = (stdout: string) => ({ value: { exitCode: 0, stdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false } })

// The world beneath: a pidfile that may exist (and the recorder's state file, as of the mock clock), and an audcap
// that answers `status` or isn't there.
function world(on: On, clock: MockClock) {
  const w = { pid: false, status: { recording: false } as object | null, runs: 0, argvs: [] as string[][], toasts: [] as string[], notes: [] as string[], stale: false, onStart: undefined as object | undefined }
  on('command.register', (_$, e) => ({ value: { command: e.name } }))
  on('session.append', (_$, e, next) => { w.notes.push(...e.message.content.map(c => (c as { text: string }).text)); return next(e) })
  on('ui.toast', (_$, e) => { w.toasts.push(e.text); return { value: undefined } })
  on('session.start', (_$, e) => ({ cwd: e.cwd }))
  on('env.get', () => ({ value: '/t/' }))
  on('fs.exists', (_$, e) => ({ value: w.pid && e.path === '/t/audcap.pid' }))
  on('fs.read', (_$, e) => {
    const s = w.status as ReturnType<typeof REC>
    const flag = (x: { state: string }) => (x.state === 'on' ? 1 : 0)
    if (e.path === '/t/audcap.pid') return { value: `1\n${s.file}\nmic=${flag(s.mic)} sys=${flag(s.sys)}\n` }
    // level_dbfs is the 1 s peak, level_short_dbfs the one the band draws: make them differ so a mix-up shows.
    const src = (x: { device: string; level_dbfs: number }) => ({ device: x.device, level_dbfs: 0, level_short_dbfs: x.level_dbfs })
    return { value: JSON.stringify({ pid: 1, started_at: new Date(clock.now() - s.elapsed_s * 1000).toISOString(), updated_at: w.stale ? 0 : clock.now() / 1000, mic: src(s.mic), sys: src(s.sys), transcript: s.transcript }) }
  })
  on('process.run', (_$, e) => {
    w.runs += 1
    w.argvs.push([...e.argv])
    const cmd = e.argv.slice(1).join(' ')
    // A detached start: the recorder comes up; stop: it goes away and prints its path.
    if (e.argv[0] === '/bin/sh') { w.pid = true; w.status = { ...REC('on', -30), transcript: w.onStart }; return ok('') }
    if (cmd === 'stop') { w.pid = false; w.status = { recording: false }; return ok('/Users/me/Documents/audcap/2026-12-18-191502.m4a\n') }
    if (cmd === 'mic toggle' || cmd === 'sys toggle') return ok(`${e.argv[1]} off\n`)
    if (w.status === null) throw new Error('spawn audcap ENOENT')
    return { value: { exitCode: 0, stdout: JSON.stringify(w.status), stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  return w
}

async function band($: Engine, bodyColumns = 120) {
  const ui = await $.ui.mount({ ...BAND, props: { ...BAND.props, bodyColumns } })
  const texts = await ui.findAll({ type: 'Text' })
  await ui.unmount()
  return texts.map(t => t.text).join('')
}

// /rec typed at the prompt.
const rec = ($: Engine) => $.command.run({ command: 'rec', args: '', origin: { kind: 'composer' }, presentation: { isFullscreen: true, columns: 100 } })
const start = ($: Engine) => $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })

test('idle: draws nothing and spawns nothing', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  await start($)
  const runs = w.runs
  await clock.advance(10_000)
  expect(w.runs).toBe(runs)
  expect(await band($)).toBe('')
})

test('recording: live row, updates on mic off, gone after stop', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  await start($)
  w.pid = true
  for (const db of [-45, -20, -5]) { w.status = REC('on', db); await clock.advance(250) }
  expect(await band($)).toBe('● REC 03:12  mic ON ·····▃▆█ MacBook Pro Microphone  sys OFF ········  · 2026-12-18-191502.m4a  ■ stop')
  w.status = REC('off', -120)
  await clock.advance(250)
  expect(await band($)).toMatch(/mic OFF ····▃▆█· /)
  w.pid = false
  await clock.advance(250)
  expect(await band($)).toBe('')
})

test('eight bars, newest right, sampled 4 times a second without spawning, and the input device name shortened to fit', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  await start($)
  w.pid = true
  const runs = w.runs
  for (const db of [-70, -60, -52, -45, -37, -30, -22, -15, -7, -1]) { w.status = REC('on', db, 'Yeti Nano'); await clock.advance(250) }
  // Ten samples in 2.5 s, none by running audcap: only the last eight are drawn.
  expect(w.runs).toBe(runs)
  expect(await band($)).toBe('● REC 03:12  mic ON ▂▃▄▅▆▇██ Yeti Nano  sys OFF ········  · 2026-12-18-191502.m4a  ■ stop')
  // A long name is cut with … to the room left, and nothing else is cut.
  const name = 'Aggregate Device (Yeti Nano + BlackHole 2ch)'
  w.status = REC('on', -1, name)
  await clock.advance(250)
  const bare = (await band($, 1)).length
  expect(await band($, bare + 1 + name.length)).toMatch(/Aggregate Device \(Yeti Nano \+ BlackHole 2ch\)  sys OFF/)
  const cut = await band($, bare + name.length)
  expect(cut.length).toBe(bare + name.length)
  expect(cut).toMatch(/Aggregate Device \(Yeti Nano \+ BlackHole 2c…  sys OFF ········  · 2026-12-18-191502\.m4a  ■ stop$/)
  // A terminal narrower than the bare row: the name goes first, the rest stays.
  expect(await band($, bare)).toBe('● REC 03:12  mic ON ▃▄▅▆▇███  sys OFF ········  · 2026-12-18-191502.m4a  ■ stop')
})

test('a recorder that died leaves its pidfile: the band goes away instead of freezing', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  await start($)
  w.pid = true
  w.status = REC('on', -20)
  await clock.advance(250)
  expect(await band($)).toMatch(/^● REC/)
  w.stale = true
  await clock.advance(250)
  expect(await band($)).toBe('')
})

test('missing binary: a hint, dropped once installed', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  w.status = null
  await start($)
  expect(await band($)).toMatch(/install\.sh/)
  w.status = { recording: false }
  await clock.advance(30_000)
  expect(await band($)).toBe('')
})

test('clicking mic or sys in the band toggles it', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  await start($)
  w.pid = true
  w.status = REC('on', -20)
  await clock.advance(250)
  const ui = await $.ui.mount(BAND)
  await ui.press({ key: 'mic' })
  await ui.press({ key: 'sys' })
  await ui.unmount()
  expect(w.argvs.filter(a => a[1] !== 'status')).toEqual([['audcap', 'mic', 'toggle'], ['audcap', 'sys', 'toggle']])
})

test('/rec starts a detached recorder when idle, stops it when recording', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  await start($)
  const started = await rec($)
  expect(started.text).toBe('recording to /Users/me/Documents/audcap/2026-12-18-191502.m4a')
  expect(started.context).toEqual(['audcap: recording started, writing to /Users/me/Documents/audcap/2026-12-18-191502.m4a'])
  const sh = w.argvs.find(a => a[0] === '/bin/sh')!
  expect(sh[2]).toMatch(/^\/usr\/bin\/perl -MPOSIX -e 'POSIX::setsid\(\); exec @ARGV' audcap rec <\/dev\/null >\/dev\/null 2>>"\$\{TMPDIR:-\/tmp\/\}audcap\.log" &$/)
  await clock.advance(250)
  expect(await band($)).toMatch(/^● REC/)
  const stopped = await rec($)
  expect(stopped.text).toBe('saved /Users/me/Documents/audcap/2026-12-18-191502.m4a')
  expect(stopped.context).toEqual(['audcap: recording stopped, saved to /Users/me/Documents/audcap/2026-12-18-191502.m4a'])
  expect(stopped.isTextDisplayOnly).toBe(true)
  expect(await band($)).toBe('')
})

test('the stop button stops and toasts the path', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  await start($)
  w.pid = true
  w.status = REC('on', -20)
  await clock.advance(250)
  const ui = await $.ui.mount(BAND)
  await ui.press({ key: 'stop' })
  await ui.unmount()
  expect(w.argvs.some(a => a[1] === 'stop')).toBe(true)
  expect(w.toasts).toEqual(['saved /Users/me/Documents/audcap/2026-12-18-191502.m4a'])
  expect(w.notes).toEqual(['audcap: recording stopped, saved to /Users/me/Documents/audcap/2026-12-18-191502.m4a'])
})

test('/rec with audcap missing says so', async ($, on) => {
  const clock = mock.clock(on)
  const w = world(on, clock)
  w.status = null
  await start($)
  expect((await rec($)).text).toMatch(/not on PATH/)
})

test('txt mark: on, failed, hidden when off, and counted in the width', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  await start($)
  w.pid = true
  const show = async (t: object | undefined, columns?: number) => {
    w.status = { ...REC('on', -20), transcript: t }
    await clock.advance(250)
    return band($, columns)
  }
  const without = await show(undefined)
  expect(without).not.toMatch(/txt/)
  expect((await show(transcript('off'))).replace(/[·▁-█]/g, '')).toBe(without.replace(/[·▁-█]/g, ''))
  expect(await show(transcript('starting', null))).toMatch(/ sys OFF ·{8}  txt …  · /)
  const full = await show(transcript('on'), 200)
  expect(full).toMatch(/ sys OFF ·{8}  txt ON  · 2026-12-18-191502\.m4a  ■ stop$/)
  expect((await show(transcript('on'), full.length - 1)).length).toBe(full.length - 1) // the device name gives way
  expect(await show(transcript('failed', null, 'helper crashed, signal 11'))).toMatch(/  txt ERR  · /)
  const ui = await $.ui.mount(BAND)
  expect((await ui.findAll({ type: 'Text' })).find(t => t.text === '  txt ERR')?.props.color).toBe('error')
  await ui.unmount()
})

test('start and stop messages carry the transcript', async ($, on) => {
  const clock = mock.clock(on, { now: 1_800_000_000_000 })
  const w = world(on, clock)
  await start($)
  w.onStart = transcript('starting', null)
  expect((await rec($)).text).toBe('recording to /Users/me/Documents/audcap/2026-12-18-191502.m4a, transcribing (ko-KR)')
  w.status = { ...REC('on', -20), transcript: transcript('on') }
  expect((await rec($)).context).toEqual([`audcap: recording stopped, saved to /Users/me/Documents/audcap/2026-12-18-191502.m4a, transcript ${TXT}`])
  w.onStart = transcript('failed', null, 'needs macOS 26')
  expect((await rec($)).text).toMatch(/\.m4a, transcription failed: needs macOS 26$/)
})
