import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

let version = "0.1.0" // the release tag without its "v"; release.sh checks that they match

// MARK: - helpers

let pidPath = NSTemporaryDirectory() + "audcap.pid"
let statePath = NSTemporaryDirectory() + "audcap.state.json" // live data from the recorder, for `status`
let env = ProcessInfo.processInfo.environment
let home = env["HOME"] ?? NSHomeDirectory()

func die(_ msg: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("audcap: \(msg)\n".utf8))
    exit(code)
}

func elog(_ msg: String) { fputs("audcap: \(msg)\n", stderr) } // not FileHandle, which throws if stderr is gone or full

func check(_ err: OSStatus, _ what: String) {
    if err != noErr { die("\(what) failed (OSStatus \(err))") }
}

func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func getProp<T: BitwiseCopyable>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T) -> T? {
    var a = addr(sel), v = initial, size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
}

func getIDs(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var a = addr(sel, scope), size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &ids) == noErr ? ids : []
}

func getString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = addr(sel), size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var s: Unmanaged<CFString>?
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr else { return nil }
    return s?.takeRetainedValue() as String?
}

let system = AudioObjectID(kAudioObjectSystemObject)
func streamCount(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int { getIDs(dev, kAudioDevicePropertyStreams, scope).count }
func inputStreamCount(_ dev: AudioObjectID) -> Int { streamCount(dev, kAudioObjectPropertyScopeInput) }

func findMic(_ query: String?) -> AudioObjectID {
    if let q = query {
        let match = getIDs(system, kAudioHardwarePropertyDevices).first {
            inputStreamCount($0) > 0 && (getString($0, kAudioDevicePropertyDeviceUID) == q || getString($0, kAudioObjectPropertyName) == q)
        }
        guard let m = match else { die("no input device named or with UID '\(q)'") }
        return m
    }
    guard let d = getProp(system, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0)), d != 0 else { die("no default input device") }
    return d
}

// MARK: - pidfile (line 1 pid, line 2 path, line 3 "mic=1 sys=0 txt=0"; '-' = source not recorded)

struct PidFile { var pid: pid_t; var path: String; var mic: String; var sys: String; var txt: String? }

func readPidFile() -> PidFile? {
    guard let s = try? String(contentsOfFile: pidPath, encoding: .utf8) else { return nil }
    let l = s.split(separator: "\n").map(String.init)
    guard l.count >= 3, let pid = pid_t(l[0]) else { return nil }
    let kv = Dictionary(uniqueKeysWithValues: l[2].split(separator: " ").compactMap { p -> (String, String)? in
        let x = p.split(separator: "="); return x.count == 2 ? (String(x[0]), String(x[1])) : nil
    })
    return PidFile(pid: pid, path: l[1], mic: kv["mic"] ?? "-", sys: kv["sys"] ?? "-", txt: kv["txt"])
}

func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

func runningRecorder() -> PidFile {
    guard let p = readPidFile(), alive(p.pid) else { die("no recording in progress") }
    return p
}

// MARK: - lock-free SPSC ring of mono Float32 (RT thread -> writer thread)

final class Ring: @unchecked Sendable {
    let cap: Int
    let data: UnsafeMutablePointer<Float>
    let w = Atomic<Int>(0), r = Atomic<Int>(0) // monotonic frame counters
    init(frames: Int) { cap = frames; data = .allocate(capacity: frames); data.initialize(repeating: 0, count: frames) }
}

final class Shared: @unchecked Sendable {
    let micOn = Atomic<Bool>(true), sysOn = Atomic<Bool>(true)
    let micPeak = Atomic<UInt32>(0), sysPeak = Atomic<UInt32>(0)
    let dropped = Atomic<Int>(0), bufferCount = Atomic<Int>(-1)
}

final class Writer: @unchecked Sendable {
    let file: AVAudioFile, ring: Ring, buf: AVAudioPCMBuffer
    let stopFlag = Atomic<Bool>(false), failed = Atomic<Bool>(false)
    let done = DispatchSemaphore(value: 0)
    var error: Error?

    init(file: AVAudioFile, ring: Ring) {
        self.file = file; self.ring = ring
        buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192)!
    }

    func start() { Thread { self.run() }.start() }

    func finish() -> Error? { stopFlag.store(true, ordering: .releasing); done.wait(); return error }

    private func run() {
        while true {
            let stopping = stopFlag.load(ordering: .acquiring)
            drain()
            if stopping || failed.load(ordering: .relaxed) { break }
            usleep(20_000)
        }
        file.close()
        done.signal()
    }

    private func drain() {
        let M = buf.floatChannelData![0]
        while true {
            let r = ring.r.load(ordering: .relaxed), w = ring.w.load(ordering: .acquiring)
            let n = min(w - r, Int(buf.frameCapacity))
            if n == 0 { return }
            for i in 0..<n { M[i] = ring.data[(r + i) % ring.cap] }
            buf.frameLength = AVAudioFrameCount(n)
            do { try file.write(from: buf) } catch { self.error = error; failed.store(true, ordering: .relaxed); return }
            ring.r.store(r + n, ordering: .releasing)
        }
    }
}

// MARK: - control subcommands

func usage() -> Never {
    die("""
    usage:
      audcap rec [-o <file.m4a>] [--no-mic] [--no-sys] [--mute mic|sys] [--mic <name|uid>]
                 [--transcribe <lang>|on|off]
          --mute records the source but starts it off (`audcap mic on` later); --no-* never opens it
          without -o: <dir>/YYYY-MM-DD-HHMMSS.m4a, <dir> = $AUDCAP_DIR, else "dir = <path>"
          in ~/.config/audcap/config, else ~/Documents/audcap
          output is mono AAC, 64 kbps unless "bitrate = <bps|Nk>" is set in ~/.config/audcap/config
          --transcribe writes finished lines to <file>.txt while recording (default: "transcribe" in the config, else off)
      audcap mic on|off|toggle
      audcap sys on|off|toggle
      audcap txt on|off|toggle [--lang <lang>]     live transcription of the running recording
      audcap transcribe <file> [--lang <lang>]     an existing recording, to <file>.txt
      audcap langs [add <lang>]                    transcription languages (* = installed), install one
      audcap status [--json]
      audcap stop
      audcap devices
      audcap --version
    """, 2)
}

/// Value of `key = value` in ~/.config/audcap/config (first non-empty one), nil if absent.
func configValue(_ key: String) -> String? {
    guard let s = try? String(contentsOfFile: home + "/.config/audcap/config", encoding: .utf8) else { return nil }
    for line in s.split(separator: "\n") {
        let l = line.trimmingCharacters(in: .whitespaces)
        guard !l.hasPrefix("#"), let eq = l.firstIndex(of: "="), l[..<eq].trimmingCharacters(in: .whitespaces) == key else { continue }
        let v = l[l.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if !v.isEmpty { return v }
    }
    return nil
}

/// Directory for default recordings: $AUDCAP_DIR, then `dir = <path>` in ~/.config/audcap/config, then ~/Documents/audcap.
func defaultDir() -> String {
    func expand(_ p: String) -> String { p == "~" ? home : p.hasPrefix("~/") ? home + p.dropFirst(1) : p }
    if let d = env["AUDCAP_DIR"], !d.isEmpty { return expand(d) }
    return configValue("dir").map(expand) ?? home + "/Documents/audcap"
}

/// AAC bit rate from `bitrate = <bps | Nk>` in the config file, default 64000.
func configBitrate() -> Int {
    guard let v = configValue("bitrate") else { return 64_000 }
    let k = v.lowercased().hasSuffix("k")
    if let n = Int(k ? String(v.dropLast()) : v), n > 0 { return k ? n * 1000 : n }
    die("invalid bitrate \"\(v)\" in ~/.config/audcap/config (use bits per second or a k suffix, e.g. 64000 or 64k)", 2)
}

func defaultOutPath() -> String {
    let dir = defaultDir()
    do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
    catch { die("cannot create \(dir): \(error.localizedDescription)") }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd-HHmmss"
    return dir + "/" + f.string(from: Date()) + ".m4a"
}

func devicesCmd() {
    let all = getIDs(system, kAudioHardwarePropertyDevices)
    for (title, scope, sel) in [("inputs", kAudioObjectPropertyScopeInput, kAudioHardwarePropertyDefaultInputDevice),
                                ("outputs", kAudioObjectPropertyScopeOutput, kAudioHardwarePropertyDefaultOutputDevice)] {
        let def = getProp(system, sel, AudioObjectID(0))
        print("\(title):")
        for d in all where streamCount(d, scope) > 0 {
            let name = getString(d, kAudioObjectPropertyName) ?? "?"
            let uid = scope == kAudioObjectPropertyScopeInput ? "  (\(getString(d, kAudioDevicePropertyDeviceUID) ?? "?"))" : ""
            print("\(d == def ? "*" : " ") \(name)\(uid)")
        }
    }
}

// MARK: - status display

typealias Seg = (text: String, sgr: String)

/// Terminal columns of a character: 2 for Hangul, CJK and emoji, 0 for controls (never printed).
func cols(_ c: Character) -> Int {
    let u = c.unicodeScalars.first!
    switch u.value {
    case 0..<0x20, 0x7F..<0xA0: return 0
    case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0xA4CF, 0xA960...0xA97F, 0xAC00...0xD7A3, 0xF900...0xFAFF,
         0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD: return 2
    default: return u.properties.isEmojiPresentation || c.unicodeScalars.contains { $0.value == 0xFE0F } ? 2 : 1
    }
}
func cols(_ s: String) -> Int { s.reduce(0) { $0 + cols($1) } }

/// The longest start of `s` that fits `w` columns.
func fit(_ s: some StringProtocol, _ w: Int) -> String {
    var used = 0
    return String(s.prefix { used += cols($0); return used <= w })
}

/// Styled segments cut to `w` columns (a cut ends in …); returns the string and the width of each character in it.
func render(_ segs: [Seg], _ w: Int) -> (String, [Int]) {
    var out = "", widths: [Int] = [], used = 0
    for (t0, sgr) in segs where used < w {
        let t = t0.filter { cols($0) > 0 }
        let s = used + cols(t) > w ? fit(t, w - used - 1) + "…" : t
        out += sgr.isEmpty ? s : "\u{1B}[\(sgr)m\(s)\u{1B}[0m"
        widths += s.map { cols($0) }
        used = s == t ? used + cols(s) : w
    }
    return (out, widths)
}

/// Terminal rows a printed line takes at `c` columns; a wide character that does not fit the last column wraps whole.
func rowsTaken(_ widths: [Int], _ c: Int) -> Int {
    var rows = 1, x = 0
    for w in widths { if x + w > c { rows += 1; x = 0 }; x += w }
    return rows
}

/// Cut the middle of `p` with … to fit `budget` columns, keeping the end (and so the extension).
func midCut(_ p: String, _ budget: Int) -> String {
    if cols(p) <= budget { return p }
    if budget < 2 { return fit(p, budget) }
    let ext = (p as NSString).pathExtension
    let tail = min(budget - 1, max(cols(ext) + 7, budget / 3)), head = budget - 1 - tail
    var used = 0
    let end = p.reversed().prefix { used += cols($0); return used <= tail }.count
    return fit(p, head) + "…" + String(p.suffix(end))
}

/// dBFS of a peak; 0 (digital silence) and anything below -120 dB land on -120.
func dbfs(_ peak: Float) -> Float { 20 * log10(max(peak, 1e-6)) }

/// One gauge cell: 8 block heights over -60...0 dBFS; green below -18, yellow below -6, red above.
func gaugeCell(_ db: Float) -> Seg {
    let i = Int(max(0, min(7, ((db + 60) / 60 * 8).rounded(.down))))
    return (String("▁▂▃▄▅▆▇█".dropFirst(i).prefix(1)), db < -18 ? "32" : db < -6 ? "33" : "31")
}

func sourceRow(_ name: String, _ used: Bool, _ on: Bool, _ hist: [Float], _ dev: String) -> [Seg] {
    var r: [Seg] = [("  ", ""), (name, "1"), ("  ", "")]
    guard used else { return r + [("—    ", "2"), ("not recorded", "2")] }
    r.append(on ? ("ON ", "32") : ("OFF", "90"))
    r.append(("  ", ""))
    r += on ? hist.map(gaugeCell) : [(String(repeating: "·", count: hist.count), "90")]
    return r + [("   ", ""), (dev, on ? "" : "2")]
}

func termSize() -> (cols: Int, rows: Int) {
    var ws = winsize()
    return ioctl(2, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 ? (Int(ws.ws_col), Int(ws.ws_row)) : (80, 24)
}

/// State, language and file name of the transcript, in the columns of `sourceRow`.
func txtRow(_ live: Live) -> [Seg] {
    let (label, sgr) = ["on": ("ON ", "32"), "off": ("OFF", "90"), "failed": ("ERR", "31")][live.state] ?? ("...", "33")
    var r: [Seg] = [("  ", ""), ("txt", "1"), ("  ", ""), (label, sgr), ("  ", "")]
    if live.state == "failed" { return r + [(live.error ?? "", "31")] }
    r.append((live.lang ?? "", live.state == "off" ? "2" : ""))
    return live.created || live.active ? r + [("  ", ""), ((live.path as NSString).lastPathComponent, live.state == "off" ? "2" : "")] : r
}

/// A finished line "HH:MM:SS mic: text".
func lineRow(_ l: String) -> [Seg] {
    let p = l.split(separator: " ", maxSplits: 2).map(String.init)
    return p.count == 3 ? [("  ", ""), (p[0], "2"), (" ", ""), (p[1], "1"), (" ", ""), (p[2], "")] : [("  " + l, "")]
}

func control(_ src: String, _ action: String) {
    let p = runningRecorder()
    let cur = src == "mic" ? p.mic : p.sys
    if cur == "-" { die("\(src) is not being recorded (started with --no-\(src))") }
    let want: String
    switch action {
    case "on": want = "1"
    case "off": want = "0"
    case "toggle": want = cur == "1" ? "0" : "1"
    default: usage()
    }
    if want != cur {
        kill(p.pid, src == "mic" ? SIGUSR1 : SIGUSR2)
        // wait for the recorder to confirm through the pidfile
        for _ in 0..<100 {
            if let q = readPidFile(), (src == "mic" ? q.mic : q.sys) == want { break }
            usleep(20_000)
        }
    }
    let now = readPidFile().map { src == "mic" ? $0.mic : $0.sys }
    guard now == want else { die("recorder did not confirm \(src) change") }
    print("\(src) \(want == "1" ? "on" : "off")")
}

/// The recorder's state file, nil if it was left by another recorder.
func liveState(_ pid: pid_t) -> [String: Any]? {
    let st = (try? Data(contentsOf: URL(fileURLWithPath: statePath))).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    return (st?["pid"] as? Int) == Int(pid) ? st : nil
}

/// Recorder state for `status`: the pidfile (on/off, always current) plus the state file (names, levels, ~200 ms old).
func statusCmd(_ json: Bool) {
    guard let p = readPidFile(), alive(p.pid) else {
        print(json ? "{\"recording\": false}" : "not recording")
        return
    }
    let live = liveState(p.pid)
    let startedAt = live?["started_at"] as? String
    let started = startedAt.flatMap { ISO8601DateFormatter().date(from: $0) }
    let elapsed = started.map { max(0, Int(Date().timeIntervalSince($0))) }
    func src(_ key: String, _ flag: String) -> [String: Any] {
        let s = live?[key] as? [String: Any]
        if flag == "-" { return ["state": "absent", "device": NSNull(), "level_dbfs": NSNull()] }
        return ["state": flag == "1" ? "on" : "off", "device": s?["device"] ?? NSNull(), "level_dbfs": s?["level_dbfs"] ?? NSNull()]
    }
    let mic = src("mic", p.mic), sys = src("sys", p.sys)
    if json {
        let o: [String: Any] = ["recording": true, "pid": Int(p.pid), "file": p.path, "started_at": startedAt ?? NSNull(),
                                "elapsed_s": elapsed ?? NSNull(), "mic": mic, "sys": sys, "transcript": live?["transcript"] ?? NSNull()]
        let d = try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: d, as: UTF8.self))
    } else {
        func part(_ n: String, _ s: [String: Any]) -> String {
            let st = s["state"] as! String
            if st == "absent" { return "\(n) absent" }
            let lvl = (s["level_dbfs"] as? Double).map { String(format: " %.0f dBFS", $0) } ?? ""
            return "\(n) \(st.uppercased())\(lvl) (\(s["device"] as? String ?? "?"))"
        }
        let e = elapsed ?? 0
        var txt = ""
        if let t = live?["transcript"] as? [String: Any], let state = t["state"] as? String {
            txt = " | txt \(state.uppercased())"
            if state != "off", let l = t["language"] as? String { txt += " \(l)" }
            if let why = t["error"] as? String { txt += " (\(why))" }
        }
        print(String(format: "recording %02d:%02d:%02d pid %d %@ | ", e / 3600, e / 60 % 60, e % 60, p.pid, p.path)
              + part("mic", mic) + " | " + part("sys", sys) + txt)
    }
}

func stopCmd() {
    let p = runningRecorder()
    kill(p.pid, SIGTERM)
    for _ in 0..<1500 { // up to 30 s
        if !alive(p.pid) { print(p.path); return }
        usleep(20_000)
    }
    die("recorder (pid \(p.pid)) did not exit within 30 s")
}

// MARK: - rec

func rec(_ args: [String]) {
    var out: String?, useMic = true, useSys = true, micQuery: String?, muted: Set<String> = []
    var transcribe = configValue("transcribe") ?? "off"
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "-o": out = it.next()
        case "--no-mic": useMic = false
        case "--no-sys": useSys = false
        case "--mic": micQuery = it.next(); if micQuery == nil { usage() }
        case "--mute": guard let s = it.next(), s == "mic" || s == "sys" else { usage() }; muted.insert(s)
        case "--transcribe": guard let l = it.next() else { usage() }; transcribe = l
        default: usage()
        }
    }
    if !useMic && !useSys { die("nothing to record (--no-mic and --no-sys)", 2) }
    if let p = readPidFile(), alive(p.pid) { die("already recording to \(p.path) (pid \(p.pid))") }
    let bitrate = configBitrate()
    let outPath = out ?? defaultOutPath()
    let url = URL(fileURLWithPath: outPath).standardizedFileURL
    if FileManager.default.fileExists(atPath: url.path) { die("\(url.path) already exists") }
    if useMic && AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
        elog("warning: microphone access is denied for this terminal, mic will be silent")
    }

    // system audio tap
    var tapID = AudioObjectID(kAudioObjectUnknown)
    var tapUID = ""
    if useSys {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        check(AudioHardwareCreateProcessTap(desc, &tapID), "AudioHardwareCreateProcessTap")
        tapUID = desc.uuid.uuidString
    }

    // aggregate: main = output device (clock of the tapped audio), mic drift-compensated
    guard let outDev = getProp(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)), outDev != 0,
          let outUID = getString(outDev, kAudioDevicePropertyDeviceUID) else { die("no default output device") }
    var subs: [[String: Any]] = []
    var micIdx = -1, sysIdx = -1, streams = 0
    subs.append([kAudioSubDeviceUIDKey: outUID]) // the output device leads the list either way: it is the clock
    streams += inputStreamCount(outDev)
    let outName = getString(outDev, kAudioObjectPropertyName) ?? outUID
    var micName = ""
    if useMic {
        let mic = findMic(micQuery)
        guard let micUID = getString(mic, kAudioDevicePropertyDeviceUID) else { die("cannot read mic UID") }
        micName = getString(mic, kAudioObjectPropertyName) ?? micUID
        if micUID == outUID {
            micIdx = 0 // same device (e.g. a headset): its input streams are already in the list
        } else {
            subs.append([kAudioSubDeviceUIDKey: micUID, kAudioSubDeviceDriftCompensationKey: true])
            micIdx = streams
            streams += inputStreamCount(mic)
        }
    }
    if useSys { sysIdx = streams; streams += 1 } // taps follow sub-device streams
    var desc: [String: Any] = [
        kAudioAggregateDeviceNameKey: "audcap",
        kAudioAggregateDeviceUIDKey: "audcap-" + UUID().uuidString,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceMainSubDeviceKey: outUID,
        kAudioAggregateDeviceSubDeviceListKey: subs,
    ]
    if useSys {
        desc[kAudioAggregateDeviceTapListKey] = [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: false]]
    }
    var agg = AudioObjectID(kAudioObjectUnknown)
    check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg), "AudioHardwareCreateAggregateDevice")
    func cleanupDevices() {
        AudioHardwareDestroyAggregateDevice(agg)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
    }
    let rate = getProp(agg, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0
    if rate <= 0 { cleanupDevices(); die("aggregate device has no sample rate") }

    let file: AVAudioFile
    do {
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: bitrate,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    } catch {
        cleanupDevices(); try? FileManager.default.removeItem(at: url) // the path did not exist before, so a half-made file is ours
        die("cannot create \(url.path) at bitrate \(bitrate) (AAC mono at \(Int(rate)) Hz): \(error.localizedDescription)")
    }

    let shared = Shared()
    shared.micOn.store(useMic && !muted.contains("mic"), ordering: .relaxed)
    shared.sysOn.store(useSys && !muted.contains("sys"), ordering: .relaxed)
    let ring = Ring(frames: Int(rate) * 4)
    let writer = Writer(file: file, ring: ring)
    writer.start()
    let tee = Tee(frames: Int(rate) * 60)

    // Real-time IOProc: mix the tap and mic (each averaged L/R to mono) into the ring. No allocation, locks or I/O here.
    var procID: AudioDeviceIOProcID?
    check(AudioDeviceCreateIOProcIDWithBlock(&procID, agg, nil) { _, inData, _, _, _ in
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        shared.bufferCount.store(abl.count, ordering: .relaxed)
        func src(_ i: Int) -> (UnsafePointer<Float>, Int, Int)? {
            guard i >= 0, i < abl.count, let d = abl[i].mData, abl[i].mNumberChannels > 0 else { return nil }
            let ch = Int(abl[i].mNumberChannels)
            return (UnsafePointer(d.assumingMemoryBound(to: Float.self)), ch, Int(abl[i].mDataByteSize) / (4 * ch))
        }
        let sys = src(sysIdx), mic = src(micIdx)
        let frames = max(sys?.2 ?? 0, mic?.2 ?? 0)
        if frames == 0 { return }
        let sg: Float = shared.sysOn.load(ordering: .relaxed) ? 1 : 0
        let mg: Float = shared.micOn.load(ordering: .relaxed) ? 1 : 0
        let wi = ring.w.load(ordering: .relaxed), ri = ring.r.load(ordering: .acquiring)
        let n = min(frames, ring.cap - (wi - ri))
        var sp: Float = 0, mp: Float = 0
        let td = tee.begin(wi, n), tcap = tee.cap
        for i in 0..<n {
            var sm: Float = 0, mm: Float = 0
            if let (p, ch, f) = sys, i < f {
                let a = p[i * ch], b = ch > 1 ? p[i * ch + 1] : a
                sp = max(sp, abs(a), abs(b)); sm = (a + b) * 0.5 * sg
            }
            if let (p, ch, f) = mic, i < f {
                let a = p[i * ch], b = ch > 1 ? p[i * ch + 1] : a
                mp = max(mp, abs(a), abs(b)); mm = (a + b) * 0.5 * mg
            }
            ring.data[(wi + i) % ring.cap] = sm + mm
            if let td { let j = (wi + i) % tcap * 2; td[j] = mm; td[j + 1] = sm } // after the mute gain: muted is never transcribed
        }
        if td != nil { tee.w.store(wi + n, ordering: .releasing) }
        ring.w.store(wi + n, ordering: .releasing)
        if n < frames { shared.dropped.add(frames - n, ordering: .relaxed) }
        // peaks accumulate until the UI takes them (exchange), so a 100 ms tick sees the loudest callback
        if sp > Float(bitPattern: shared.sysPeak.load(ordering: .relaxed)) { shared.sysPeak.store(sp.bitPattern, ordering: .relaxed) }
        if mp > Float(bitPattern: shared.micPeak.load(ordering: .relaxed)) { shared.micPeak.store(mp.bitPattern, ordering: .relaxed) }
    }, "AudioDeviceCreateIOProcIDWithBlock")
    check(AudioDeviceStart(agg, procID), "AudioDeviceStart")

    // UI / state (main queue only from here on)
    let interactive = isatty(0) == 1 && isatty(2) == 1
    var stopping = false
    let live = Live(tee: tee, path: url.deletingPathExtension().path + ".txt",
                    sources: [useMic ? "mic" : nil, useSys ? "sys" : nil].compactMap { $0 }.joined(separator: ","), rate: Int(rate))
    var origTerm = termios()
    func state(_ use: Bool, _ on: borrowing Atomic<Bool>) -> String { use ? (on.load(ordering: .relaxed) ? "1" : "0") : "-" }
    func writePid() {
        let s = "\(getpid())\n\(url.path)\nmic=\(state(useMic, shared.micOn)) sys=\(state(useSys, shared.sysOn)) txt=\(live.active ? 1 : 0)\n"
        do { try s.write(toFile: pidPath, atomically: true, encoding: .utf8) } catch { elog("cannot write \(pidPath): \(error)") }
    }
    writePid()

    // Rows redrawn in place: rewind to the top of the block, rewrite each row, never wider than the terminal.
    var micHist = [Float](repeating: -120, count: 10), sysHist = micHist
    var micSilent = 0, tick = 0 // micSilent: consecutive ticks of exact digital silence
    var lastRows: [[Int]] = [] // character widths of each row as last drawn
    var shownPath = outPath
    let startedAt = ISO8601DateFormatter().string(from: Date())
    func writeState() {
        func peak(_ hist: ArraySlice<Float>) -> Double { Double(String(format: "%.1f", hist.max() ?? -120))! }
        // level_dbfs: peak of the last ~1 s (what `status` reports). level_short_dbfs: of the last 3 ticks (~300 ms), for the plugin's band.
        func src(_ use: Bool, _ dev: String, _ hist: [Float]) -> [String: Any] {
            ["device": use ? dev : NSNull(), "level_dbfs": use ? peak(hist[...]) : NSNull(),
             "level_short_dbfs": use ? peak(hist.suffix(3)) : NSNull()]
        }
        let o: [String: Any] = ["pid": Int(getpid()), "file": url.path, "started_at": startedAt, "updated_at": Date().timeIntervalSince1970,
                                "mic": src(useMic, micName, micHist), "sys": src(useSys, outName, sysHist), "transcript": live.json]
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: URL(fileURLWithPath: statePath), options: .atomic) }
    }
    writeState()
    if home.count > 1 && (shownPath == home || shownPath.hasPrefix(home + "/")) { shownPath = "~" + shownPath.dropFirst(home.count) }

    // Escape to put the cursor at the top of the block. After a resize the terminal may have reflowed the old rows
    // (shortcut: assumes it did, a terminal that does not reflow would be rewound too far).
    func rewind() -> String {
        if lastRows.isEmpty { return "" }
        let c = termSize().cols
        let rows = lastRows.reduce(0) { $0 + rowsTaken($1, c) }
        return "\u{1B}[\(rows)A\r" + (rows == lastRows.count ? "" : "\u{1B}[J")
    }

    func draw() {
        let size = termSize(), w = size.cols - 1 // the last column stays empty so nothing ever wraps
        let secs = ring.w.load(ordering: .relaxed) / Int(rate)
        let muted = useMic && shared.micOn.load(ordering: .relaxed) && micSilent >= 30 // mic ON but 3 s of exact zeros
        let clock = String(format: " %02d:%02d:%02d  ", secs / 3600, secs / 60 % 60, secs % 60)
        var rows: [[Seg]] = [
            [(muted && tick / 5 % 2 == 1 ? " " : "●", "31"), (" REC", "1;31"), (clock, ""), (midCut(shownPath, w - 5 - clock.count), "")],
            sourceRow("mic", useMic, shared.micOn.load(ordering: .relaxed), micHist, micName),
            sourceRow("sys", useSys, shared.sysOn.load(ordering: .relaxed), sysHist, outName),
            txtRow(live),
            [("  [m] mic  [s] sys  [t] txt  [q] stop", "2")],
        ]
        rows += live.recent.suffix(max(0, size.rows - rows.count - 1)).map(lineRow) // a block taller than the screen can't be rewound
        let cut = rows.map { render($0, w) }
        FileHandle.standardError.write(Data((rewind() + cut.map { $0.0 + "\u{1B}[K\n" }.joined() + "\u{1B}[J").utf8))
        lastRows = cut.map { $0.1 }
    }

    func toggle(_ name: String, _ use: Bool, _ flag: borrowing Atomic<Bool>) {
        guard use else { if !interactive { elog("\(name) is not being recorded") }; return }
        let on = !flag.load(ordering: .relaxed)
        flag.store(on, ordering: .relaxed)
        writePid()
        if !interactive { elog("\(name) \(on ? "on" : "off")") }
    }

    func stop(_ code: Int32 = 0) {
        if stopping { return }
        stopping = true
        AudioDeviceStop(agg, procID)
        AudioDeviceDestroyIOProcID(agg, procID!)
        let err = writer.finish()
        cleanupDevices()
        if interactive { tcsetattr(0, TCSANOW, &origTerm); FileHandle.standardError.write(Data((rewind() + "\u{1B}[J\u{1B}[?25h").utf8)) }
        unlink(pidPath); unlink(statePath)
        let d = shared.dropped.load(ordering: .relaxed)
        if d > 0 { elog("warning: dropped \(d) frames (writer fell behind)") }
        let known = interactive ? nil : live.error // already an event line
        let complete = live.finish(5)              // only now: the recording is closed
        if let e = live.error, e != known { elog("warning: transcription failed (\(e))") }
        if live.created { elog((complete ? "transcript " : "transcript still being finished: ") + live.path) }
        if let err { die("write failed: \(err.localizedDescription)") }
        if !interactive { elog("stopped") }
        print(url.path)
        exit(code)
    }

    live.changed = { event in
        if stopping { return } // the pidfile and state file are gone or going
        writePid()
        writeState()
        if let event, !interactive { elog(event) }
    }

    signal(SIGPIPE, SIG_IGN) // a dead transcription helper or a closed stderr must not end the recording
    var sources: [DispatchSourceSignal] = []
    for (sig, action) in [(SIGINT, { stop() }), (SIGTERM, { stop() }), (SIGHUP, { stop() }),
                          (SIGUSR1, { toggle("mic", useMic, shared.micOn) }),
                          (SIGUSR2, { toggle("sys", useSys, shared.sysOn) }),
                          (SIGURG, { takeRequest(live); unlink(requestPath) }),
                          (SIGWINCH, { if interactive { draw() } })] as [(Int32, () -> Void)] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler(handler: action)
        s.resume()
        sources.append(s)
    }

    if interactive {
        tcgetattr(0, &origTerm)
        var raw = origTerm
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO) // keep ISIG so Ctrl-C still stops cleanly
        tcsetattr(0, TCSANOW, &raw)
        let keys = DispatchSource.makeReadSource(fileDescriptor: 0, queue: .main)
        keys.setEventHandler {
            var c: UInt8 = 0
            guard read(0, &c, 1) == 1 else { keys.cancel(); return }
            switch c {
            case UInt8(ascii: "m"): toggle("mic", useMic, shared.micOn)
            case UInt8(ascii: "s"): toggle("sys", useSys, shared.sysOn)
            case UInt8(ascii: "t"): live.active ? live.turnOff() : live.turnOn()
            case UInt8(ascii: "q"): stop()
            default: break
            }
        }
        keys.resume()
        _keepAlive = keys
        FileHandle.standardError.write(Data("\u{1B}[?25l".utf8))
    } else {
        elog("recording to \(url.path) (mic: \(useMic ? micName : "none"), sys: \(useSys ? "all processes" : "none"), \(Int(rate)) Hz) "
            + "mic=\"\(useMic ? micName : "-")\" sys=\"\(useSys ? outName : "-")\" rate=\(Int(rate)) file=\(url.path)")
    }

    var checkedLayout = false
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
    timer.setEventHandler {
        if writer.failed.load(ordering: .relaxed) { stop(1) }
        let n = shared.bufferCount.load(ordering: .relaxed)
        if !checkedLayout && n >= 0 {
            checkedLayout = true
            if n != streams { elog("warning: expected \(streams) input buffers, got \(n); channel mapping may be off") }
        }
        let mp = Float(bitPattern: shared.micPeak.exchange(0, ordering: .relaxed))
        let sp = Float(bitPattern: shared.sysPeak.exchange(0, ordering: .relaxed))
        micHist.removeFirst(); micHist.append(dbfs(mp))
        sysHist.removeFirst(); sysHist.append(dbfs(sp))
        micSilent = mp == 0 ? micSilent + 1 : 0
        tick += 1
        live.tick()
        if tick % 2 == 0 { writeState() }
        if interactive { draw() }
    }
    timer.resume()
    _keepAlive2 = (sources, timer)
    if transcribe != "off" { live.turnOn(transcribe == "on" ? nil : transcribe) } // last: the recording is already running
    dispatchMain()
}

nonisolated(unsafe) var _keepAlive: Any?
nonisolated(unsafe) var _keepAlive2: Any?

// MARK: - main

let argv = Array(CommandLine.arguments.dropFirst())
switch argv.first {
case "rec": rec(Array(argv.dropFirst()))
case "mic", "sys": if argv.count == 2 { control(argv[0], argv[1]) } else { usage() }
case "txt": txtCmd(Array(argv.dropFirst()))
case "transcribe": transcribeCmd(Array(argv.dropFirst()))
case "_transcribe": transcribeHelper(Array(argv.dropFirst()))
case "langs": langsCmd(Array(argv.dropFirst()))
case "status": if argv.count == 1 || (argv.count == 2 && argv[1] == "--json") { statusCmd(argv.count == 2) } else { usage() }
case "stop": stopCmd()
case "devices": devicesCmd()
case "--version": print("audcap \(version)")
default: usage()
}
