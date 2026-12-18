// What `audcap status --json` prints (see the repo README).
// state 'absent': started with --no-mic/--no-sys, nothing to toggle.
export type AudcapSource = { state: 'on' | 'off' | 'absent'; device: string | null; level_dbfs: number | null }
export type AudcapStatus = {
  recording: boolean
  file?: string
  elapsed_s?: number
  mic?: AudcapSource
  sys?: AudcapSource
}
// What the band draws: a recording, the missing-binary hint, or nothing.
export type AudcapView =
  | { kind: 'rec'; elapsed: number; file: string; mic: AudcapSource | null; sys: AudcapSource | null; micLevels: number[]; sysLevels: number[] }
  | { kind: 'missing' }
  | null

declare module 'claude-code' {
  interface PluginState {
    audcap: { view: AudcapView }
  }
}
