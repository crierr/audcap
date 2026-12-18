# audcap

Record system audio and the microphone at the same time into an `.m4a` (AAC, mono, 64 kbps) on macOS 15+, without touching your sound devices.

System audio comes from a Core Audio process tap (all processes, stereo mixdown, averaged to mono when mixed). The tap and the mic sit in one private aggregate device (the mic is drift-compensated against the output device clock), and one IOProc mixes them. Nothing is installed and no default device changes; the aggregate and tap disappear when audcap exits.

## Install

```sh
./install.sh              # release build, copied to ~/.local/bin
./install.sh /usr/local/bin   # or another directory on PATH
```

Rerun it to update.

## Usage

```sh
audcap rec                                 # mic (default input) + system audio, to the default path (below)
audcap rec -o meeting.m4a                  # same, to a file of your choice
audcap rec -o out.m4a --mic "Yeti Nano"    # pick a mic by name or UID
audcap rec -o out.m4a --mute mic           # system audio only, mic recorded but off (`audcap mic on` later)
audcap rec -o out.m4a --mute sys           # mic only, system audio off until `audcap sys on`
audcap rec -o out.m4a --no-mic             # never open the mic (no Microphone permission needed)
audcap rec -o out.m4a --no-sys             # never tap system audio

audcap devices                             # list inputs and outputs (* = system default)
audcap mic on|off|toggle                   # control the running recorder
audcap sys on|off|toggle
audcap status [--json]                     # what the recorder is doing now
audcap stop                                # finalize, wait, print the file path
```

**Default path.** Without `-o` the file is `<dir>/YYYY-MM-DD-HHMMSS.m4a` (local time), and `<dir>` is, in order:

1. the `AUDCAP_DIR` environment variable,
2. a `dir = <path>` line in `~/.config/audcap/config` (`~` is expanded, blank lines and `#` comments are ignored),
3. `~/Documents/audcap`.

The directory is created if missing. With `-o` nothing is created.

**Format.** One channel (L and R of each source averaged, then the two sources summed) at the device's sample rate (typically 48 kHz), AAC at 64 kbps: made for speech and transcription. Set `bitrate = <value>` in `~/.config/audcap/config`, in bits per second or with a `k` suffix (`64000`, `64k`, `96k`); there is no flag or environment variable for it. A value that is not a positive number, or that the AAC encoder rejects for mono at the recording's sample rate, stops `rec` at start with an error naming the value.

```
# ~/.config/audcap/config
dir = ~/rec
bitrate = 64k
```

**Status.** `audcap status --json` prints one JSON object on stdout; `audcap status` prints the same as one line. With no recorder running (or a stale pidfile) it is `{"recording": false}`, exit 0.

```json
{"recording": true, "pid": 4242, "file": "/Users/me/Documents/audcap/2026-12-18-101500.m4a",
 "started_at": "2026-12-18T10:15:00Z", "elapsed_s": 72,
 "mic": {"state": "on", "device": "Yeti Nano", "level_dbfs": -23.4},
 "sys": {"state": "off", "device": "MacBook Pro Speakers", "level_dbfs": -120.0}}
```

`state` is `on`, `off` (including a source started with `--mute`) or `absent` (started with `--no-mic`/`--no-sys`, so `mic on`/`sys on` can't turn it on; then `device` and `level_dbfs` are `null`). `level_dbfs` is the peak of the last ~1 s, as in the TTY gauge (-120 is digital silence), and is reported even while the source is off. The recorder rewrites `$TMPDIR/audcap.state.json` every ~200 ms for this. That file also carries `level_short_dbfs` (the peak of the last ~300 ms, which the plugin's band reads 4 times a second), `started_at` and `updated_at` (epoch seconds); `status --json` leaves the last two out and reports only `level_dbfs`.

- Muting writes silence, so the timeline stays continuous.
- `rec` refuses to overwrite an existing file.
- One recorder at a time. It writes `$TMPDIR/audcap.pid` (pid, output path, `mic=1 sys=0`; `-` means the source is not recorded). `mic`/`sys` send SIGUSR1/SIGUSR2 only when the state must change, then wait for the recorder to confirm through the pidfile.
- SIGINT, SIGTERM and SIGHUP finalize the file. `stop` sends SIGTERM and waits (up to 30 s) for the recorder to exit.

**In a terminal** (stdin and stderr are TTYs) you get four rows, redrawn in place and cut to the terminal width:

```
● REC 00:01:12  ~/rec/2026-12-18-weekly-sync-with-platform-team.m4a
  mic  ON   ▁▂▃▅▆▇▅▃▂▁   Yeti Nano
  sys  OFF  ··········   MacBook Pro Speakers
  [m] mic  [s] sys  [q] stop
```

Each gauge is the last second of peak levels (-60 to 0 dBFS, green → yellow at -18, red at -6). The mic row names the recorded input, the sys row the output device whose clock the tap follows. Press `m` / `s` to toggle mic / system audio, `q` (or Ctrl-C) to stop. The ● blinks when the mic is ON but has delivered only digital silence for 3 s (muted at the hardware, wrong input).

**Non-interactive** (scripts, agents): one event line per change on stderr, the final path on stdout. The start line ends with `mic="<name>" sys="<name>" rate=<hz> file=<path>` (`-` for a source that is not recorded). Typical use:

```sh
audcap rec -o /tmp/call.m4a >/dev/null 2>/tmp/audcap.log &
audcap mic off            # prints "mic off"
audcap stop               # prints /tmp/call.m4a once it is playable
```

Exit codes: 0 ok, 1 runtime error, 2 usage error.

## Plugin

`plugin/` is a Claude Code plugin for driving audcap from a session (it needs the CLI installed above; it builds nothing):

- **`/audcap`** (listed as `/audcap:audcap`): a skill only you can start; Claude never starts a recording on its own. `/audcap` or `/audcap start` records mic + system audio to the default path, `/audcap system only` (mic recorded but off, so `/audcap mic on` works later), `/audcap mic only` (likewise for system audio), `/audcap mic off`, `/audcap sys toggle`, `/audcap status`, `/audcap stop` (prints the finished file; ask for a transcript to hand it to a transcription skill).
- **`/rec`**: starts a recording (both sources, default path) if none runs, else stops it, with no model turn; prints the file path or the error. The recorder is started detached (`sh -c 'audcap rec … &'`, log in `$TMPDIR/audcap.log`), so it outlives the command and the session.
- **A band above the prompt** while a recording runs, whoever started it: `● REC 03:12  mic ON ▁▃▅▇▅▂▁▁ MacBook Pro Microphone  sys OFF ········  · 2026-12-18-191502.m4a  ■ stop` (eight-bar level histories, one bar per 250 ms with the newest on the right, and the input device's name, shortened with … on a narrow terminal). Four times a second it checks for `$TMPDIR/audcap.pid` and, only while that exists, reads it and `$TMPDIR/audcap.state.json` directly, so idle sessions do nothing and recording ones spawn nothing. If `audcap` is not on PATH it shows a one-line hint instead. Click `mic …` or `sys …` to toggle that source and `■ stop` to stop (clicks reach the band in the fullscreen terminal); elsewhere focus the band with ctrl+x tab and press `m`, `s` or `x`.

Install from this checkout (a local marketplace, read straight from this folder):

```sh
claude plugin marketplace add ~/src/audcap
claude plugin install audcap@audcap
```

After editing `plugin/`, bump `version` in `plugin/.claude-plugin/plugin.json` and run `claude plugin update audcap@audcap`, then `/reload-plugins` (the installed copy is a snapshot in the plugin cache, keyed by version: `/reload-plugins` alone re-reads that snapshot, not this folder). Remove it with `claude plugin uninstall audcap@audcap` and `claude plugin marketplace remove audcap`. Tests: `claude plugin test plugin`.

## Permissions

macOS asks the app that runs audcap (your terminal, e.g. Terminal, iTerm, Ghostty) for:

- **System Audio Recording** — System Settings › Privacy & Security › Screen & System Audio Recording (the "System Audio Recording Only" list). Without it the tap records silence.
- **Microphone** — System Settings › Privacy & Security › Microphone. Without it the mic records silence (audcap warns if access is denied). Not needed with `--no-mic`.

The first recording may wait on these prompts; click Allow and run it again if the file is silent.
