import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

// MARK: - helpers

let pidPath = NSTemporaryDirectory() + "audcap.pid"
let statePath = NSTemporaryDirectory() + "audcap.state.json" // live data from the recorder, for `status`
let env = ProcessInfo.processInfo.environment
let home = env["HOME"] ?? NSHomeDirectory()

func die(_ msg: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("audcap: \(msg)\n".utf8))
    exit(code)
}

func elog(_ msg: String) { FileHandle.standardError.write(Data("audcap: \(msg)\n".utf8)) }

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

// MARK: - pidfile (line 1 pid, line 2 path, line 3 "mic=1 sys=0"; '-' = source not recorded)

struct PidFile { var pid: pid_t; var path: String; var mic: String; var sys: String }

func readPidFile() -> PidFile? {
    guard let s = try? String(contentsOfFile: pidPath, encoding: .utf8) else { return nil }
    let l = s.split(separator: "\n").map(String.init)
    guard l.count >= 3, let pid = pid_t(l[0]) else { return nil }
    let kv = Dictionary(uniqueKeysWithValues: l[2].split(separator: " ").compactMap { p -> (String, String)? in
        let x = p.split(separator: "="); return x.count == 2 ? (String(x[0]), String(x[1])) : nil
    })
    return PidFile(pid: pid, path: l[1], mic: kv["mic"] ?? "-", sys: kv["sys"] ?? "-")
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
          --mute records the source but starts it off (`audcap mic on` later); --no-* never opens it
          without -o: <dir>/YYYY-MM-DD-HHMMSS.m4a, <dir> = $AUDCAP_DIR, else "dir = <path>"
          in ~/.config/audcap/config, else ~/Documents/audcap
          output is mono AAC, 64 kbps unless "bitrate = <bps|Nk>" is set in ~/.config/audcap/config
      audcap mic on|off|toggle
      audcap sys on|off|toggle
      audcap status [--json]
      audcap stop
      audcap devices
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

/// Styled segments cut to `w` visible characters (a cut ends in …); returns the string and its visible length.
func render(_ segs: [Seg], _ w: Int) -> (String, Int) {
    var out = "", used = 0
    for (t, sgr) in segs where used < w {
        let s = used + t.count > w ? String(t.prefix(max(0, w - used - 1))) + "…" : t
        out += sgr.isEmpty ? s : "\u{1B}[\(sgr)m\(s)\u{1B}[0m"
        used += s.count
    }
    return (out, used)
}

/// Cut the middle of `p` with … to fit `budget`, keeping the end (and so the extension).
func midCut(_ p: String, _ budget: Int) -> String {
    if p.count <= budget { return p }
    if budget < 2 { return String(p.prefix(max(0, budget))) }
    let ext = (p as NSString).pathExtension
    let tail = min(budget - 1, max(ext.count + 7, budget / 3)), head = budget - 1 - tail
    return String(p.prefix(head)) + "…" + String(p.suffix(tail))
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

func termCols() -> Int {
    var ws = winsize()
    return ioctl(2, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 ? Int(ws.ws_col) : 80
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

/// Recorder state for `status`: the pidfile (on/off, always current) plus the state file (names, levels, ~200 ms old).
func statusCmd(_ json: Bool) {
    guard let p = readPidFile(), alive(p.pid) else {
        print(json ? "{\"recording\": false}" : "not recording")
        return
    }
    let st = (try? Data(contentsOf: URL(fileURLWithPath: statePath))).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    let live = (st?["pid"] as? Int) == Int(p.pid) ? st : nil // ignore a state file left by an older recorder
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
                                "elapsed_s": elapsed ?? NSNull(), "mic": mic, "sys": sys]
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
        print(String(format: "recording %02d:%02d:%02d pid %d %@ | ", e / 3600, e / 60 % 60, e % 60, p.pid, p.path)
              + part("mic", mic) + " | " + part("sys", sys))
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
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "-o": out = it.next()
        case "--no-mic": useMic = false
        case "--no-sys": useSys = false
        case "--mic": micQuery = it.next(); if micQuery == nil { usage() }
        case "--mute": guard let s = it.next(), s == "mic" || s == "sys" else { usage() }; muted.insert(s)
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
        for i in 0..<n {
            var m: Float = 0
            if let (p, ch, f) = sys, i < f {
                let a = p[i * ch], b = ch > 1 ? p[i * ch + 1] : a
                sp = max(sp, abs(a), abs(b)); m += (a + b) * 0.5 * sg
            }
            if let (p, ch, f) = mic, i < f {
                let a = p[i * ch], b = ch > 1 ? p[i * ch + 1] : a
                mp = max(mp, abs(a), abs(b)); m += (a + b) * 0.5 * mg
            }
            ring.data[(wi + i) % ring.cap] = m
        }
        ring.w.store(wi + n, ordering: .releasing)
        if n < frames { shared.dropped.add(frames - n, ordering: .relaxed) }
        // peaks accumulate until the UI takes them (exchange), so a 100 ms tick sees the loudest callback
        if sp > Float(bitPattern: shared.sysPeak.load(ordering: .relaxed)) { shared.sysPeak.store(sp.bitPattern, ordering: .relaxed) }
        if mp > Float(bitPattern: shared.micPeak.load(ordering: .relaxed)) { shared.micPeak.store(mp.bitPattern, ordering: .relaxed) }
    }, "AudioDeviceCreateIOProcIDWithBlock")
    check(AudioDeviceStart(agg, procID), "AudioDeviceStart")

    // UI / state (main queue only from here on)
    let interactive = isatty(0) == 1 && isatty(2) == 1
    var origTerm = termios()
    func state(_ use: Bool, _ on: borrowing Atomic<Bool>) -> String { use ? (on.load(ordering: .relaxed) ? "1" : "0") : "-" }
    func writePid() {
        let s = "\(getpid())\n\(url.path)\nmic=\(state(useMic, shared.micOn)) sys=\(state(useSys, shared.sysOn))\n"
        do { try s.write(toFile: pidPath, atomically: true, encoding: .utf8) } catch { elog("cannot write \(pidPath): \(error)") }
    }
    writePid()

    // Four rows redrawn in place: rewind to the top of the block, rewrite each row, never wider than the terminal.
    var micHist = [Float](repeating: -120, count: 10), sysHist = micHist
    var micSilent = 0, tick = 0 // micSilent: consecutive ticks of exact digital silence
    var lastLens: [Int] = [] // visible length of each row as last drawn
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
                                "mic": src(useMic, micName, micHist), "sys": src(useSys, outName, sysHist)]
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: URL(fileURLWithPath: statePath), options: .atomic) }
    }
    writeState()
    if home.count > 1 && (shownPath == home || shownPath.hasPrefix(home + "/")) { shownPath = "~" + shownPath.dropFirst(home.count) }

    // Escape to put the cursor at the top of the block. After a resize the terminal may have reflowed the old rows
    // (shortcut: assumes it did, a terminal that does not reflow would be rewound too far).
    func rewind() -> String {
        if lastLens.isEmpty { return "" }
        let c = termCols()
        let rows = lastLens.reduce(0) { $0 + max(1, ($1 + c - 1) / c) }
        return "\u{1B}[\(rows)A\r" + (rows == lastLens.count ? "" : "\u{1B}[J")
    }

    func draw() {
        let w = termCols() - 1 // the last column stays empty so nothing ever wraps
        let secs = ring.w.load(ordering: .relaxed) / Int(rate)
        let muted = useMic && shared.micOn.load(ordering: .relaxed) && micSilent >= 30 // mic ON but 3 s of exact zeros
        let clock = String(format: " %02d:%02d:%02d  ", secs / 3600, secs / 60 % 60, secs % 60)
        let rows: [[Seg]] = [
            [(muted && tick / 5 % 2 == 1 ? " " : "●", "31"), (" REC", "1;31"), (clock, ""), (midCut(shownPath, w - 5 - clock.count), "")],
            sourceRow("mic", useMic, shared.micOn.load(ordering: .relaxed), micHist, micName),
            sourceRow("sys", useSys, shared.sysOn.load(ordering: .relaxed), sysHist, outName),
            [("  [m] mic  [s] sys  [q] stop", "2")],
        ]
        let cut = rows.map { render($0, w) }
        FileHandle.standardError.write(Data((rewind() + cut.map { $0.0 + "\u{1B}[K\n" }.joined()).utf8))
        lastLens = cut.map { $0.1 }
    }

    func toggle(_ name: String, _ use: Bool, _ flag: borrowing Atomic<Bool>) {
        guard use else { if !interactive { elog("\(name) is not being recorded") }; return }
        let on = !flag.load(ordering: .relaxed)
        flag.store(on, ordering: .relaxed)
        writePid()
        if !interactive { elog("\(name) \(on ? "on" : "off")") }
    }

    var stopping = false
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
        if let err { die("write failed: \(err.localizedDescription)") }
        if !interactive { elog("stopped") }
        print(url.path)
        exit(code)
    }

    var sources: [DispatchSourceSignal] = []
    for (sig, action) in [(SIGINT, { stop() }), (SIGTERM, { stop() }), (SIGHUP, { stop() }),
                          (SIGUSR1, { toggle("mic", useMic, shared.micOn) }),
                          (SIGUSR2, { toggle("sys", useSys, shared.sysOn) }),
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
        if tick % 2 == 0 { writeState() }
        if interactive { draw() }
    }
    timer.resume()
    _keepAlive2 = (sources, timer)
    dispatchMain()
}

nonisolated(unsafe) var _keepAlive: Any?
nonisolated(unsafe) var _keepAlive2: Any?

// MARK: - main

let argv = Array(CommandLine.arguments.dropFirst())
switch argv.first {
case "rec": rec(Array(argv.dropFirst()))
case "mic", "sys": if argv.count == 2 { control(argv[0], argv[1]) } else { usage() }
case "status": if argv.count == 1 || (argv.count == 2 && argv[1] == "--json") { statusCmd(argv.count == 2) } else { usage() }
case "stop": stopCmd()
case "devices": devicesCmd()
default: usage()
}
