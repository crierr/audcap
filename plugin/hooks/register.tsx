import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import type { AudcapSource, AudcapState, AudcapStatus, AudcapTranscript, AudcapView } from '../types'

const view = atom({ plugin: 'audcap', key: 'view' } as const, null)

const BARS = '▁▂▃▄▅▆▇█'
const HISTORY = 8
const TICK_MS = 250
const MISSING_RECHECK_TICKS = 120 // 30 s
const STALE_MS = 3000 // the recorder rewrites its state file every ~200 ms; older than this means it died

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

// The transcription mark: nothing when it is off.
const TXT = { off: '', starting: '…', on: 'ON', stopping: '…', failed: 'ERR' } as const

// What a start or stop message says about the transcript.
function transcriptNote(t: AudcapTranscript | null | undefined, stopped: boolean) {
  const parts = []
  if (t?.file) parts.push(`transcript ${t.file}`)
  if (t?.state === 'failed') parts.push(`transcription failed: ${t.error}`)
  else if (!stopped && t && !t.file && t.state !== 'off') parts.push(`transcribing (${t.language})`)
  return parts.map(p => `, ${p}`).join('')
}

let busy = false
let missing = false
let ticks = 0
let pidfile = ''
let statefile = ''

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

// Start if idle, else stop: the text of /rec and the band's stop button, and a note (the full path) for the model.
async function startStop($: EngineInterface) {
  const s = await status($)
  if (s === null) throw new Error('audcap not on PATH: run ~/src/audcap/install.sh')
  let text: string
  if (s.recording) text = `saved ${await audcap($, ['stop'], 35_000)}${transcriptNote(s.transcript, true)}`
  else {
    const now = await startDetached($)
    text = `recording to ${now.file}${transcriptNote(now.transcript, false)}`
  }
  await refresh($)
  return { text, note: `audcap: ${text.replace(/^saved /, 'recording stopped, saved to ').replace(/^recording to /, 'recording started, writing to ')}` }
}

function refresh($: EngineInterface) {
  if (busy) return Promise.resolve()
  busy = true
  return tick($).finally(() => { busy = false })
}

// The recorder's files, read directly (no process): the pidfile says on/off per source, the state file the rest.
async function tick($: EngineInterface) {
  ticks += 1
  const prev = await read($, view)
  const set = async (next: AudcapView) => { if (JSON.stringify(next) !== JSON.stringify(prev)) await update($, view, () => next) }
  // Cheap idle path: no recorder writes no pidfile, so nothing is read or spawned.
  // Only while the binary is missing do we re-run it, every 30 s, to drop the hint after install.
  if (!(await $.fs.exists(pidfile).catch(() => false))) {
    if (missing && ticks % MISSING_RECHECK_TICKS === 0) missing = (await status($)) === null
    return set(missing ? { kind: 'missing' } : null)
  }
  const files = await Promise.all([$.fs.read(pidfile), $.fs.read(statefile)]).catch(() => null)
  if (files === null) return // the recorder is starting or stopping: the next tick sorts it out
  const [pid, path = '', flags = ''] = String(files[0]).split('\n')
  let st: AudcapState
  try { st = JSON.parse(String(files[1])) } catch { return }
  if (String(st.pid) !== pid) return // left by an older recorder, or the new one has not written yet
  if ((await $.clock.now()) - st.updated_at * 1000 > STALE_MS) return set(null) // a pidfile left by a crash
  const src = (key: 'mic' | 'sys'): AudcapSource | null => {
    const flag = flags.match(new RegExp(`${key}=(\\S)`))?.[1]
    const s = st[key]
    return flag === '-' || !s ? null : { state: flag === '1' ? 'on' : 'off', device: s.device, level_dbfs: s.level_short_dbfs ?? s.level_dbfs }
  }
  const p = prev?.kind === 'rec' ? prev : { micLevels: [], sysLevels: [] }
  const mic = src('mic'), sys = src('sys')
  await set({
    kind: 'rec',
    elapsed: Math.max(0, Math.floor(((await $.clock.now()) - Date.parse(st.started_at)) / 1000)),
    file: path.split('/').pop() ?? '',
    mic,
    sys,
    micLevels: push(p.micLevels, mic?.level_dbfs),
    sysLevels: push(p.sysLevels, sys?.level_dbfs),
    txt: st.transcript?.state ?? 'off', // absent: a recorder without transcription
  })
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const tmp = ((await $.env.get('TMPDIR')) ?? '/tmp/').replace(/\/?$/, '/')
    pidfile = `${tmp}audcap.pid`
    statefile = `${tmp}audcap.state.json`
    missing = (await status($)) === null
    await update($, view, () => (missing ? { kind: 'missing' } : null))
    $.clock.every(TICK_MS, () => void refresh($))
    await $.command.register({ name: 'rec', description: 'Start or stop an audcap recording now (no model turn)', immediate: true })
    return next(e)
  })

  on('command.run', { command: 'rec' }, async $ => {
    try {
      const { text, note } = await startStop($)
      return { text, context: [note], isTextDisplayOnly: true }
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
    const txt = TXT[v.txt] && `  txt ${TXT[v.txt]}`
    const fixed = `● REC ${clock(v.elapsed)}${row('mic', v.mic)}${row('sys', v.sys)}${txt}  · ${v.file}  ■ stop`.length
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
        {txt ? <Text key="txt" color={v.txt === 'failed' ? 'error' : v.txt === 'on' ? 'success' : 'warning'}>{txt}</Text> : null}
        <Text key="file" dimColor>{`  · ${v.file}`}</Text>
        <Text key="stop-gap">{'  '}</Text>
        <Button key="stop" label="stop recording" plain onPress={() => startStop($).then(
          ({ text, note }) => { $.ui.toast(text); return $.session.append({ message: { type: 'user', content: [{ type: 'text', text: note }] } }) }, // no model turn: the note rides the next request
          (err: Error) => $.ui.toast(`audcap: ${err.message}`))}>
          <Text dimColor>■ stop</Text>
        </Button>
      </Box>
    )
  })
}
