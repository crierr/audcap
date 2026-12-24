// What `audcap status --json` prints (see the repo README).
// state 'absent': started with --no-mic/--no-sys, nothing to toggle.
export type AudcapSource = { state: 'on' | 'off' | 'absent'; device: string | null; level_dbfs: number | null }
// Live transcription: mode is what it was started with (a recorder before this field sends none), file is the .txt once this recording has made one, error says why it failed.
export type AudcapTranscript = { state: 'off' | 'starting' | 'on' | 'stopping' | 'failed'; language: string | null; mode?: 'fast' | 'accurate' | null; file: string | null; error: string | null }
export type AudcapStatus = {
  recording: boolean
  file?: string
  elapsed_s?: number
  mic?: AudcapSource
  sys?: AudcapSource
  transcript?: AudcapTranscript | null
}
// What the recorder writes to $TMPDIR/audcap.state.json every ~200 ms (see the repo README). The band reads it
// 4 times a second: level_short_dbfs is the peak of the last ~300 ms, level_dbfs of the last ~1 s.
export type StateSource = { device: string | null; level_dbfs: number | null; level_short_dbfs?: number | null }
export type AudcapState = { pid: number; started_at: string; updated_at: number; mic: StateSource | null; sys: StateSource | null; transcript?: AudcapTranscript }
// What the band draws: a recording, the missing-binary hint, or nothing.
export type AudcapView =
  | { kind: 'rec'; elapsed: number; file: string; mic: AudcapSource | null; sys: AudcapSource | null; micLevels: number[]; sysLevels: number[]; txt: AudcapTranscript['state'] | null }
  | { kind: 'missing' }
  | null

// What the transcript pane draws: the recording it shows (kept after it stops) and the newest transcript lines.
export type AudcapPane = {
  pid: number; name: string; txt: AudcapTranscript['state'] | null; error: string | null; stopped: boolean; lines: string[]; mode?: 'fast' | 'accurate' | null
} | null

declare module 'claude-code' {
  interface PluginState {
    audcap: { view: AudcapView; panel: boolean; pane: AudcapPane }
  }
}
