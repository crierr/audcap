---
name: audcap
description: Record system audio and the microphone to an .m4a with the audcap CLI (start, stop, mute mic or system audio, status).
disable-model-invocation: true
argument-hint: "[start | stop | status | mic on|off|toggle | sys on|off|toggle | system only | mic only]"
---

# audcap

Drive the `audcap` CLI (macOS) to record system audio + mic. Only act on what the user asked in this
invocation; never start a recording they did not ask for.

The user's arguments: `$ARGUMENTS` (empty means "start").

## Before anything

Run `command -v audcap`. If it prints nothing, tell the user to run `~/src/audcap/install.sh` and stop.

## Map the arguments

| Arguments | Do |
| --- | --- |
| empty, `start`, `rec`, `record` | start (both sources) |
| `system only`, `sys only` | start with `--mute mic` (mic recorded but off; `mic on` works later) |
| `mic only` | start with `--mute sys` |
| `no mic` / `no sys` (the source must not be opened at all) | start with `--no-mic` / `--no-sys` |
| `mic <name>` / `with <name>` at start | start with `--mic "<name>"` (name or UID from `audcap devices`) |
| `stop`, `end`, `finish` | `audcap stop` |
| `mic on` / `mic off` / `mute mic` / `mic toggle` | `audcap mic on` / `off` / `off` / `toggle` |
| `sys on` / `sys off` / `mute system` / `sys toggle` | `audcap sys on` / `off` / `off` / `toggle` |
| `status` | `audcap status --json` |
| `devices` | `audcap devices` |
| `stop and transcribe` | stop, then hand the path to a transcription skill (below) |

## Start

1. `audcap status --json`. If `recording` is already true, say so (file, elapsed) and do not start another.
2. Start it in the background with the Bash tool's `run_in_background` (or the REPL's background form),
   with no `-o`, so the file goes to the default path, `<dir>/YYYY-MM-DD-HHMMSS.m4a`, where `<dir>` is
   `$AUDCAP_DIR`, else `dir = ...` in `~/.config/audcap/config`, else `~/Documents/audcap`:

   ```sh
   audcap rec [--mute mic | --mute sys | --no-mic | --no-sys] [--mic "<name>"] 2>/tmp/audcap.log
   ```

   Never block on it in the foreground: it runs until stopped.
3. Wait until it is really recording before you reply or send any other audcap command: poll
   `audcap status --json` about every 0.5 s for up to ~15 s until `"recording": true`. Startup
   (permissions, device setup) can take a moment. If it never comes, show `/tmp/audcap.log` and the
   background task's output; a permission problem means System Settings › Privacy & Security
   (Microphone, Screen & System Audio Recording) for the terminal app.
4. Tell the user it's recording, with the file path and the mic/sys devices from the status.
   The band above the prompt shows it live from here on.

## While recording

- Toggle: `audcap mic on|off|toggle`, `audcap sys on|off|toggle`. Muting writes silence; the timeline stays continuous.
- Check: `audcap status --json` (`state` is `on`, `off` or `absent`, absent only with `--no-*`; `level_dbfs` -120 is silence).
- If the mic level stays at -120 while `on`, the mic may be muted at the hardware or the wrong input:
  mention `audcap devices` and `--mic`.

## Stop

`audcap stop` finalizes the file and prints its path on stdout once it is playable (it can take a few
seconds). Give the user that path. Don't delete or move the recording.

## Afterwards

Only if the user asks for a transcript or summary, pass the path to a transcription skill such as
`transcribe-azure`.
