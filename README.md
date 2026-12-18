# audcap

Record system audio and the microphone at the same time into an `.m4a` (AAC, stereo) on macOS 15+, without touching your sound devices.

System audio comes from a Core Audio process tap (all processes, stereo mixdown). The tap and the mic sit in one private aggregate device (the mic is drift-compensated against the output device clock), and one IOProc mixes them. Nothing is installed and no default device changes; the aggregate and tap disappear when audcap exits.

## Install

```sh
./install.sh              # release build, copied to ~/.local/bin
./install.sh /usr/local/bin   # or another directory on PATH
```

Rerun it to update.

## Usage

```sh
audcap rec -o meeting.m4a                  # mic (default input) + system audio
audcap rec -o out.m4a --mic "Yeti Nano"    # pick a mic by name or UID
audcap rec -o out.m4a --no-mic             # system audio only
audcap rec -o out.m4a --no-sys             # mic only

audcap mic on|off|toggle                   # control the running recorder
audcap sys on|off|toggle
audcap stop                                # finalize, wait, print the file path
```

- Muting writes silence, so the timeline stays continuous.
- `rec` refuses to overwrite an existing file.
- One recorder at a time. It writes `$TMPDIR/audcap.pid` (pid, output path, `mic=1 sys=0`; `-` means the source is not recorded). `mic`/`sys` send SIGUSR1/SIGUSR2 only when the state must change, then wait for the recorder to confirm through the pidfile.
- SIGINT, SIGTERM and SIGHUP finalize the file. `stop` sends SIGTERM and waits (up to 30 s) for the recorder to exit.

**In a terminal** (stdin and stderr are TTYs) you get one status line with elapsed time and level meters; press `m` / `s` to toggle mic / system audio, `q` (or Ctrl-C) to stop.

**Non-interactive** (scripts, agents): one event line per change on stderr, the final path on stdout. Typical use:

```sh
audcap rec -o /tmp/call.m4a >/dev/null 2>/tmp/audcap.log &
audcap mic off            # prints "mic off"
audcap stop               # prints /tmp/call.m4a once it is playable
```

Exit codes: 0 ok, 1 runtime error, 2 usage error.

## Permissions

macOS asks the app that runs audcap (your terminal, e.g. Terminal, iTerm, Ghostty) for:

- **System Audio Recording** — System Settings › Privacy & Security › Screen & System Audio Recording (the "System Audio Recording Only" list). Without it the tap records silence.
- **Microphone** — System Settings › Privacy & Security › Microphone. Without it the mic records silence (audcap warns if access is denied). Not needed with `--no-mic`.

The first recording may wait on these prompts; click Allow and run it again if the file is silent.
