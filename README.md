# audcap

Record both sides of any call on macOS 15+, with a live transcript on 26+. No audio driver, no device to switch.

<p align="center">
  <img src="assets/hero.svg" width="720" alt="audcap recording a call in a terminal: moving level graphs for the microphone and for the system audio, a transcript that gains a line from each side, and at the end two files, weekly-sync.m4a and weekly-sync.txt.">
</p>

System audio comes from a Core Audio process tap (all processes, stereo mixdown, averaged to mono when mixed). The tap and the mic sit in one private aggregate device (the mic is drift-compensated against the output device clock), and one IOProc mixes them. Nothing is installed and no default device changes; the aggregate and tap disappear when audcap exits.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/crierr/audcap/main/get.sh | sh
```

This downloads the latest release, checks its SHA-256 and puts `audcap` in `~/.local/bin`. For another directory, end the line with `| sh -s -- <dir>`. It needs no sudo and does not edit your shell profile; it tells you if the directory is not on your `PATH`.

**Requirements**

- A Mac with Apple silicon. There is no Intel build.
- macOS 15 or later to record, macOS 26 or later to transcribe.
- So far it has run only on macOS 27. macOS 15 and 26 are what it is built for, not tested.

**Or download the zip** (`audcap-macos-arm64.zip`, with its `.sha256`) from the [latest release](https://github.com/crierr/audcap/releases/latest), unpack it and move `audcap` to a directory on your `PATH`. audcap is not signed with an Apple Developer ID and not notarized, so macOS blocks a copy that a browser downloaded. If you trust it, allow it as [Apple describes](https://support.apple.com/en-us/102445):

1. Run `audcap --version` once and dismiss the warning.
2. Open System Settings › Privacy & Security, scroll down and click **Open Anyway**.
3. Run `audcap --version` again and click **Open** when the warning comes back.

The `curl` line avoids this: `curl` does not put the quarantine flag on what it downloads, which is what makes macOS check it.

**Or build it** from source, with Xcode 26 or later (built so far only with Xcode 27.3):

```sh
git clone https://github.com/crierr/audcap && cd audcap
./install.sh                  # release build, copied to ~/.local/bin
./install.sh /usr/local/bin   # or another directory you can write to
```

**Update**: stop any recording, then run the `curl` line again, or `git pull` and `./install.sh`. `audcap --version` says what you have.

**Uninstall**: `rm ~/.local/bin/audcap`, and `rm -r ~/.config/audcap` if you made a config. Your recordings stay where they are (`~/Documents/audcap` by default). The [plugin](#plugin) is removed separately.

## Usage

```sh
audcap rec                                 # mic (default input) + system audio, to the default path (below)
audcap rec -o meeting.m4a                  # same, to a file of your choice
audcap rec -o out.m4a --mic "Table Mic"    # pick a mic by name or UID
audcap rec -o out.m4a --mute mic           # system audio only, mic recorded but off (`audcap mic on` later)
audcap rec -o out.m4a --mute sys           # mic only, system audio off until `audcap sys on`
audcap rec -o out.m4a --no-mic             # never open the mic (no Microphone permission needed)
audcap rec -o out.m4a --no-sys             # never tap system audio

audcap devices                             # list inputs and outputs (* = system default)
audcap mic on|off|toggle                   # control the running recorder
audcap sys on|off|toggle
audcap status [--json]                     # what the recorder is doing now
audcap stop                                # finalize, wait, print the file path

audcap rec --transcribe en-US              # also write finished lines to <recording>.txt (macOS 26+)
audcap txt on|off|toggle [--lang en-US]    # the same, in the middle of a recording
audcap transcribe <file> [--lang en-US]    # an existing recording, to <file>.txt
audcap langs                               # languages (* = installed)
audcap langs add en-US                     # download one
audcap --version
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
# transcription language when none is given; does not turn anything on
language = en-US
# every recording: on (in `language`), off, or a language
transcribe = off
# while recording: fast or accurate (files are always accurate)
transcribe_mode = fast
```

**Transcription** (optional, macOS 26 or later) uses the speech recognition built into macOS, on this Mac, with no permission prompt. It is off unless you ask for it: `--transcribe`, `audcap txt on`, `t` in the terminal, or `transcribe =` in the config.

```
# en-US, mic and sys, from 00:00:00
00:00:04 sys: Good morning everyone, let's start with the schedule for next quarter.
00:00:11 mic: Sure, but first I'd like to go over the open questions from last week.
# end 00:00:33
```

- **The file** is `<recording>.txt` beside the `.m4a`. Each line has its position in the recording and is written when the recognizer is sure of it: about a second after a pause, but in continuous speech usually around 7 s and up to about 30 s after the words. Lines of the two sources can be slightly out of order (`sort` puts them right). An existing file that is not from this recording is never touched. `txt on` again appends to the same file.
- **`mic` and `sys` are sources, not people.** They are transcribed apart. `mic` is everyone in the room. On speakers the mic hears the call too, so audcap takes the system audio out of the mic before transcribing it (never in the `.m4a`). It needs a second or two of sound to learn the room, at the start and after the volume or the mic moves, and a few words can appear under both until then. Someone talking over the call is still transcribed; someone much quieter than the speakers loses words. A muted source is not transcribed, but with `sys` muted audcap can't tell the speakers from the room: what they play then appears under `mic`, so mute the mic as well or use headphones. The same goes for speakers that lag by more than about 0.2 s, such as AirPlay.
- **Language**: one per recording; the wrong one gives nonsense. `--transcribe <lang>` or `--lang <lang>`, else `language` in the config, else the language in `transcribe = <lang>`; with none of these it is an error, not a guess. `txt on --lang <other>` switches.
- **`transcribe_mode`** is for transcription while recording, and is read when that starts. `fast` (the default) answers sooner, `accurate` hears more context first. `transcribe <file>` is always accurate.
- **It can't hurt the recording.** It runs in a process of its own. If that is missing a language, crashes or falls 60 s behind, you get one warning and the recording goes on. `stop` closes the `.m4a` first and then waits up to 5 s for the last lines; anything later is written after audcap has exited.
- **`audcap transcribe <file>`** takes any audio file macOS can read, writes times without source labels, and prints the path. The `.txt` appears only when it is complete. Here a failure is an error, exit 1, and so is a file that is still being recorded.

**Status.** `audcap status --json` prints one JSON object on stdout; `audcap status` prints the same as one line. With no recorder running (or a stale pidfile) it is `{"recording": false}`, exit 0.

```json
{"recording": true, "pid": 4242, "file": "/Users/me/Documents/audcap/2026-12-18-101500.m4a",
 "started_at": "2026-12-18T10:15:00Z", "elapsed_s": 72,
 "mic": {"state": "on", "device": "Table Mic", "level_dbfs": -23.4},
 "sys": {"state": "off", "device": "MacBook Pro Speakers", "level_dbfs": -120.0},
 "transcript": {"state": "on", "language": "en-US", "mode": "fast", "file": "/Users/me/Documents/audcap/2026-12-18-101500.txt", "error": null}}
```

`transcript.state` is `off`, `starting`, `on`, `stopping` (writing its last lines) or `failed` (then `error` says why). `mode` is `fast` or `accurate`, the one the last started transcription got (see `transcribe_mode`), `null` until one has started. `file` is `null` until this recording has made one.

`state` is `on`, `off` (including a source started with `--mute`) or `absent` (started with `--no-mic`/`--no-sys`, so `mic on`/`sys on` can't turn it on; then `device` and `level_dbfs` are `null`). `level_dbfs` is the peak of the last ~1 s, as in the TTY gauge (-120 is digital silence), and is reported even while the source is off. The recorder rewrites `$TMPDIR/audcap.state.json` every ~200 ms for this. That file also carries `level_short_dbfs` (the peak of the last ~300 ms, which the plugin's band reads 4 times a second), `started_at` and `updated_at` (epoch seconds); `status --json` leaves the last two out and reports only `level_dbfs`.

- Muting writes silence, so the timeline stays continuous.
- `rec` refuses to overwrite an existing file.
- One recorder at a time. It writes `$TMPDIR/audcap.pid` (pid, output path, `mic=1 sys=0 txt=0`; `-` means the source is not recorded). `mic`/`sys` send SIGUSR1/SIGUSR2 only when the state must change, then wait for the recorder to confirm through the pidfile. `txt` leaves its request in `$TMPDIR/audcap.txt.request`, sends SIGURG, and waits until transcription runs, has ended or has failed (exit 1).
- SIGINT, SIGTERM and SIGHUP finalize the file. `stop` sends SIGTERM and waits (up to 30 s) for the recorder to exit.
- **If the recorder dies** (a crash, `kill -9`) or the disk fills up (then it stops with an error), the `.m4a` at the announced path plays as it is, up to about the last 2 seconds; there is nothing to repair. It is written in pieces of 2 seconds (a fragmented MP4), and closing it only adds an index at the end, so dying while it closes loses no more than that. One killed in its first second or so may not open. After a normal stop it is an ordinary `.m4a`. Each piece is also flushed to the drive every 2 seconds, so a power cut should cost a few seconds, but that is by design and not tested.

**In a terminal** (stdin and stderr are TTYs) you get these rows, redrawn in place and cut to the terminal width:

```
● REC 00:01:12  ~/rec/2026-12-18-weekly-sync-with-platform-team.m4a
  mic  ON   ▁▂▃▅▆▇▅▃▂▁   Table Mic
  sys  OFF  ··········   MacBook Pro Speakers
  txt  ON   en-US  2026-12-18-weekly-sync-with-platform-team.txt
  [m] mic  [s] sys  [t] txt  [q] stop
  00:01:02 sys: Sounds good, we'll come back to that on Friday morning.
```

The last rows are the newest finished lines of the transcript, at most three.

Each gauge is the last second of peak levels (-60 to 0 dBFS, green → yellow at -18, red at -6). The mic row names the recorded input, the sys row the output device whose clock the tap follows. Press `m` / `s` / `t` to toggle mic / system audio / transcription, `q` (or Ctrl-C) to stop. The ● blinks when the mic is ON but has delivered only digital silence for 3 s (muted at the hardware, wrong input).

**Non-interactive** (scripts, agents): one event line per change on stderr, the final path on stdout. The start line ends with `mic="<name>" sys="<name>" rate=<hz> file=<path>` (`-` for a source that is not recorded). With transcription there is a line when it starts, ends or fails, and `transcript <path>` at the end. Typical use:

```sh
audcap rec -o /tmp/call.m4a >/dev/null 2>/tmp/audcap.log &
audcap mic off            # prints "mic off"
audcap stop               # prints /tmp/call.m4a once it is playable
```

Exit codes: 0 ok, 1 runtime error, 2 usage error.

## Plugin

`plugin/` is a Claude Code plugin for driving audcap from a session (it needs the CLI installed above; it builds nothing):

- **`/audcap`** (listed as `/audcap:audcap`): a skill only you can start; Claude never starts a recording on its own. `/audcap` or `/audcap start` records mic + system audio to the default path, `/audcap system only` (mic recorded but off, so `/audcap mic on` works later), `/audcap mic only` (likewise for system audio), `/audcap mic off`, `/audcap sys toggle`, `/audcap transcribe en-US` (start with transcription), `/audcap txt on`, `/audcap status`, `/audcap stop` (prints the finished file; ask for a transcript to hand it to a transcription skill).
- **`/rec`**: starts a recording (both sources, default path) if none runs, else stops it, with no model turn; prints the file path or the error. The recorder is started detached (`sh -c 'audcap rec … &'`, log in `$TMPDIR/audcap.log`), so it outlives the command and the session. It transcribes if the config says `transcribe = …`; the messages at start and stop then name the language and the transcript.
- **A band above the prompt** while a recording runs, whoever started it: `● REC 03:12  mic ON ▁▃▅▇▅▂▁▁ Table Mic  sys OFF  txt OFF  panel OFF  · 2026-12-18-191502.m4a  ■ stop` (eight-bar level histories, one bar per 250 ms with the newest on the right, and the input device's name). The letter that presses each button is marked in its word (bold, accent colour): **m**ic, **s**ys, **t**xt, **p**anel, st**o**p. Bars are coloured as in the terminal: green, yellow from -18 dBFS, red from -6. A source that is off shows just `mic OFF`, with no graph or device name, and its columns go to the rest of the row; one that is on but silent shows dots. `txt` is `OFF`, `ON`, `…` (starting or stopping) or a red `ERR`; it and `panel` are missing only for a recorder without transcription. As the terminal narrows the row gives up, in turn: the device name (shortened, then gone), the file name, `REC` and the double spaces, the gauges (shorter, then gone), and last the `panel` button. Four times a second it checks for `$TMPDIR/audcap.pid` and, only while that exists, reads it and `$TMPDIR/audcap.state.json` directly, so idle sessions do nothing and recording ones spawn nothing. If `audcap` is not on PATH it shows a one-line hint instead. Click a word to toggle or stop (clicks reach the band in the fullscreen terminal), or focus the band with ctrl+x tab (the focus may be on any mod's row) and press `m`, `s`, `t`, `p` or `o`. Another row's hotkey on the same letter wins, and while the focus is on a row that has a text field none of these keys is taken. They do nothing at the prompt or in a pane. A failed toggle shows why.
- **A live transcript panel**, off at the start of every session: the band's `panel` button (`p`) opens and closes it, in this session only. It is docked beside the chat on a fullscreen terminal from 110 columns, else above the prompt. It shows the recording's `.txt` with time, source (`mic` and `sys` in different colours) and text, newest at the bottom. While transcription is starting or on, the line above it names the mode (`live · fast · <file>.txt`); in a narrow panel the file name is cut first. Scroll up and it stays where you are, scroll back to the end and it follows again. It says when transcription is off, starting, has heard nothing yet or failed, and it closes when the recording ends, however it ends (the next recording starts with it closed; the `.txt` stays). Only the newest 300 lines are drawn (the file has all of them). It neither turns transcription on or off nor gives Claude anything: it is for your eyes. The file is read only while the panel is open, and only when it has grown.
- **Asking about the meeting**: when this session starts transcription (the `txt` button, or `/rec` with `transcribe` set in the config), Claude is told the transcript's path, with no model turn. Ask about the meeting and it reads the file, only the new lines after the first time; it does not read it otherwise. Other sessions are not told. What it reads leaves this Mac.

Install it from GitHub:

```sh
claude plugin marketplace add https://github.com/crierr/audcap
claude plugin install audcap@audcap
```

Update it with `claude plugin marketplace update audcap` and `claude plugin update audcap@audcap`, then restart Claude Code. Remove it with `claude plugin uninstall audcap@audcap` and `claude plugin marketplace remove audcap`.

To work on it, add your checkout instead (`claude plugin marketplace add ./` in its folder), a local marketplace read straight from there. After editing `plugin/`, bump `version` in `plugin/.claude-plugin/plugin.json` and run `claude plugin update audcap@audcap`, then `/reload-plugins` (the installed copy is a snapshot in the plugin cache, keyed by version: `/reload-plugins` alone re-reads that snapshot, not this folder). Tests: `claude plugin test plugin`, `test/transcribe.sh` for transcription in the CLI (silent; needs macOS 26 and the en-US model), and `test/crash.sh` for what a killed recorder leaves (silent, about 2 minutes). `./release.sh <tag>` builds the release zip, `test/get.sh` tests the installer with it.

## Permissions

macOS asks the app that runs audcap (your terminal, e.g. Terminal, iTerm, Ghostty) for:

- **System Audio Recording** — System Settings › Privacy & Security › Screen & System Audio Recording (the "System Audio Recording Only" list). Without it the tap records silence.
- **Microphone** — System Settings › Privacy & Security › Microphone. Without it the mic records silence (audcap warns if access is denied). Not needed with `--no-mic`.

Transcription needs no permission.

The first recording may wait on these prompts; click Allow and run it again if the file is silent.

## License

[MIT](LICENSE)
