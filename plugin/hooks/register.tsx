import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import type { AudcapSource, AudcapStatus, AudcapView } from '../types'

const view = atom({ plugin: 'audcap', key: 'view' } as const, null)

const BARS = '▁▂▃▄▅▆▇█'
const HISTORY = 5
const MISSING_RECHECK_TICKS = 30

// -60..0 dBFS onto the bar glyphs; below -60 (incl. -120 digital silence) is '·'.
export function bar(db: number | null) {
  if (db === null || db < -60) return '·'
  return BARS[Math.min(BARS.length - 1, Math.floor(((db + 60) / 60) * BARS.length))]
}

export function clock(s: number) {
  const pad = (n: number) => String(Math.floor(n)).padStart(2, '0')
  const h = Math.floor(s / 3600)
  return (h ? `${h}:` : '') + `${pad((s % 3600) / 60)}:${pad(s % 60)}`
}

// Newest on the right; a short history is padded on the left with silence so a gauge is always HISTORY bars.
const push = (levels: number[], db: number | null | undefined) => [...levels, db ?? -120].slice(-HISTORY)
const gauge = (levels: number[]) => [...Array(Math.max(0, HISTORY - levels.length)).fill(-120), ...levels].map(bar).join('')

// The longest device name that fits `room` columns, ending in … when cut; '' when not even 1 char + … fits.
export function fit(name: string, room: number) {
  if (name.length <= room) return name
  return room >= 2 ? `${name.slice(0, room - 1)}…` : ''
}

let busy = false
let missing = false
let ticks = 0
let pidfile = ''

// Returns the status, or null when the binary can't be started.
async function status($: EngineInterface): Promise<AudcapStatus | null> {
  try {
    const r = await $.process.run(['audcap', 'status', '--json'], { timeoutMs: 3000 })
    return JSON.parse(r.stdout) as AudcapStatus
  } catch (err) {
    // Not JSON (an old build without --json): treat as not recording, not missing.
    return err instanceof SyntaxError ? { recording: false } : null
  }
}

// Runs audcap with args; resolves its stdout, or throws with its stderr (or the spawn error).
async function audcap($: EngineInterface, args: string[], timeoutMs = 5000) {
  const r = await $.process.run(['audcap', ...args], { timeoutMs })
  if (r.exitCode !== 0) throw new Error(r.stderr.trim().replace(/^audcap: /, '') || `audcap ${args.join(' ')} failed`)
  return r.stdout.trim()
}

// Start a recorder that outlives this call and the session: sh backgrounds it with no pipes back to us and exits
// at once; perl's setsid (macOS has no setsid command) puts it in a session of its own, so the hangup or SIGTERM
// that hits the session's process group when Claude Code or its terminal goes away does not reach it.
const DETACHED = "/usr/bin/perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' audcap rec </dev/null >/dev/null 2>>\"${TMPDIR:-/tmp/}audcap.log\" &"
async function startDetached($: EngineInterface) {
  await $.process.run(['/bin/sh', '-c', DETACHED], { timeoutMs: 5000 })
  for (let i = 0; i < 30; i++) {
    const s = await status($)
    if (s?.recording) return s
    await $.clock.sleep(500)
  }
  const log = await $.fs.read(pidfile.replace(/pid$/, 'log')).catch(() => '')
  throw new Error(`did not start: ${String(log).trim().split('\n').pop() || 'no output'}`)
}

// Start if idle, else stop: the text of /rec and the band's stop button.
async function startStop($: EngineInterface) {
  const s = await status($)
  if (s === null) throw new Error('audcap not on PATH: run ~/src/audcap/install.sh')
  const text = s.recording ? `saved ${await audcap($, ['stop'], 35_000)}` : `recording to ${(await startDetached($)).file}`
  await refresh($)
  return text
}

function refresh($: EngineInterface) {
  if (busy) return Promise.resolve()
  busy = true
  return tick($).finally(() => { busy = false })
}

async function tick($: EngineInterface) {
  ticks += 1
  // Cheap idle path: no recorder writes no pidfile, so no process is spawned.
  // Only while the binary is missing do we re-run it, every 30 ticks, to drop the hint after install.
  const hasPid = await $.fs.exists(pidfile).catch(() => false)
  if (!hasPid && !(missing && ticks % MISSING_RECHECK_TICKS === 0)) {
    if (!missing && (await read($, view)) !== null) await update($, view, () => null)
    return
  }
  const s = await status($)
  missing = s === null
  const prev = await read($, view)
  let next: AudcapView = null
  if (missing) next = { kind: 'missing' }
  else if (s?.recording) {
    const p = prev?.kind === 'rec' ? prev : { micLevels: [], sysLevels: [] }
    next = {
      kind: 'rec',
      elapsed: s.elapsed_s ?? 0,
      file: (s.file ?? '').split('/').pop() ?? '',
      mic: s.mic ?? null,
      sys: s.sys ?? null,
      micLevels: push(p.micLevels, s.mic?.level_dbfs),
      sysLevels: push(p.sysLevels, s.sys?.level_dbfs),
    }
  }
  if (JSON.stringify(next) !== JSON.stringify(prev)) await update($, view, () => next)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    pidfile = `${((await $.env.get('TMPDIR')) ?? '/tmp/').replace(/\/?$/, '/')}audcap.pid`
    missing = (await status($)) === null
    await update($, view, () => (missing ? { kind: 'missing' } : null))
    $.clock.every(1000, () => void refresh($))
    await $.command.register({ name: 'rec', description: 'Start or stop an audcap recording now (no model turn)', immediate: true })
    return next(e)
  })

  on('command.run', { command: 'rec' }, async $ => {
    try {
      return { text: await startStop($), isTextDisplayOnly: true }
    } catch (err) {
      return { text: `audcap: ${(err as Error).message}`, isTextDisplayOnly: true }
    }
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    const v = await read($, view)
    if (v === null || e.props.hasSurvey) return next(e)
    const { Box, Button, Text } = $.ui.resolve(e)
    if (v.kind === 'missing') {
      return (
        <Box>
          <Text dimColor>audcap not on PATH: run ~/src/audcap/install.sh</Text>
        </Box>
      )
    }
    // Width of the row with every gauge drawn and no device name; the name gets what is left (and its leading space).
    const row = (name: string, s: AudcapSource | null) =>
      s === null || s.state === 'absent' ? `  ${name} —` : `  ${name} ${s.state.toUpperCase()} ${'·'.repeat(HISTORY)}`
    const fixed = `● REC ${clock(v.elapsed)}${row('mic', v.mic)}${row('sys', v.sys)}  · ${v.file}  ■ stop`.length
    const micDevice = v.mic?.state === 'absent' || !v.mic?.device ? '' : fit(v.mic.device, e.props.bodyColumns - fixed - 1)
    // A press (a click in the fullscreen terminal, or Enter once ctrl+x tab focuses the band) toggles the source.
    const toggle = (name: string) => () =>
      audcap($, [name, 'toggle']).then(() => refresh($), (err: Error) => $.ui.toast(`audcap: ${err.message}`))
    const src = (name: string, s: AudcapSource | null, levels: number[], device = '') =>
      s === null || s.state === 'absent'
        ? [<Text key={name} dimColor>{`  ${name} —`}</Text>]
        : [
            <Text key={`${name}-gap`}>{'  '}</Text>,
            <Button key={name} label={`${name} toggle`} plain onPress={toggle(name)}>
              <Text>{`${name} `}</Text>
              {s.state === 'on' ? <Text color="success">ON</Text> : <Text dimColor>OFF</Text>}
              <Text dimColor={s.state !== 'on'}>{` ${gauge(levels)}`}</Text>
              {device ? <Text>{` ${device}`}</Text> : null}
            </Button>,
          ]
    return (
      <Box>
        <Text key="dot" color="error">● </Text>
        <Text key="rec" bold>{`REC ${clock(v.elapsed)}`}</Text>
        {src('mic', v.mic, v.micLevels, micDevice)}
        {src('sys', v.sys, v.sysLevels)}
        <Text key="file" dimColor>{`  · ${v.file}`}</Text>
        <Text key="stop-gap">{'  '}</Text>
        <Button key="stop" label="stop recording" plain onPress={() => startStop($).then(t => $.ui.toast(t), (err: Error) => $.ui.toast(`audcap: ${err.message}`))}>
          <Text dimColor>■ stop</Text>
        </Button>
      </Box>
    )
  })
}
