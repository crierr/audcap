import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

// MARK: - helpers

let pidPath = NSTemporaryDirectory() + "audcap.pid"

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
func inputStreamCount(_ dev: AudioObjectID) -> Int { getIDs(dev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).count }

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

// MARK: - lock-free SPSC ring of stereo interleaved Float32 (RT thread -> writer thread)

final class Ring: @unchecked Sendable {
    let cap: Int
    let data: UnsafeMutablePointer<Float>
    let w = Atomic<Int>(0), r = Atomic<Int>(0) // monotonic frame counters
    init(frames: Int) { cap = frames; data = .allocate(capacity: frames * 2); data.initialize(repeating: 0, count: frames * 2) }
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
        let L = buf.floatChannelData![0], R = buf.floatChannelData![1]
        while true {
            let r = ring.r.load(ordering: .relaxed), w = ring.w.load(ordering: .acquiring)
            let n = min(w - r, Int(buf.frameCapacity))
            if n == 0 { return }
            for i in 0..<n { let j = ((r + i) % ring.cap) * 2; L[i] = ring.data[j]; R[i] = ring.data[j + 1] }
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
      audcap rec -o <file.m4a> [--no-mic] [--no-sys] [--mic <name|uid>]
      audcap mic on|off|toggle
      audcap sys on|off|toggle
      audcap stop
    """, 2)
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
    var out: String?, useMic = true, useSys = true, micQuery: String?
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "-o": out = it.next()
        case "--no-mic": useMic = false
        case "--no-sys": useSys = false
        case "--mic": micQuery = it.next(); if micQuery == nil { usage() }
        default: usage()
        }
    }
    guard let outPath = out else { usage() }
    if !useMic && !useSys { die("nothing to record (--no-mic and --no-sys)", 2) }
    let url = URL(fileURLWithPath: outPath).standardizedFileURL
    if FileManager.default.fileExists(atPath: url.path) { die("\(url.path) already exists") }
    if let p = readPidFile(), alive(p.pid) { die("already recording to \(p.path) (pid \(p.pid))") }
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
        desc[kAudioAggregateDeviceTapAutoStartKey] = true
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
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    } catch { cleanupDevices(); die("cannot create \(url.path): \(error.localizedDescription)") }

    let shared = Shared()
    shared.micOn.store(useMic, ordering: .relaxed)
    shared.sysOn.store(useSys, ordering: .relaxed)
    let ring = Ring(frames: Int(rate) * 4)
    let writer = Writer(file: file, ring: ring)
    writer.start()

    // Real-time IOProc: mix the tap and mic into the ring. No allocation, locks or I/O here.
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
            var l: Float = 0, r: Float = 0
            if let (p, ch, f) = sys, i < f {
                let a = p[i * ch], b = ch > 1 ? p[i * ch + 1] : a
                sp = max(sp, abs(a), abs(b)); l += a * sg; r += b * sg
            }
            if let (p, ch, f) = mic, i < f {
                let a = p[i * ch], b = ch > 1 ? p[i * ch + 1] : a
                mp = max(mp, abs(a), abs(b)); l += a * mg; r += b * mg
            }
            let j = ((wi + i) % ring.cap) * 2
            ring.data[j] = l; ring.data[j + 1] = r
        }
        ring.w.store(wi + n, ordering: .releasing)
        if n < frames { shared.dropped.add(frames - n, ordering: .relaxed) }
        shared.sysPeak.store(sp.bitPattern, ordering: .relaxed)
        shared.micPeak.store(mp.bitPattern, ordering: .relaxed)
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
        if interactive { tcsetattr(0, TCSANOW, &origTerm); FileHandle.standardError.write(Data("\u{1B}[?25h\n".utf8)) }
        unlink(pidPath)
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
                          (SIGUSR2, { toggle("sys", useSys, shared.sysOn) })] as [(Int32, () -> Void)] {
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
    } else {
        elog("recording to \(url.path) (mic: \(useMic ? micName : "none"), sys: \(useSys ? "all processes" : "none"), \(Int(rate)) Hz)")
    }

    func meter(_ use: Bool, _ on: borrowing Atomic<Bool>, _ peak: borrowing Atomic<UInt32>) -> String {
        guard use else { return "--  " + String(repeating: " ", count: 12) }
        let p = Float(bitPattern: peak.load(ordering: .relaxed))
        let db = 20 * log10(max(p, 1e-6))
        let bars = max(0, min(10, Int((db + 60) / 6)))
        let st = on.load(ordering: .relaxed) ? "on " : "OFF"
        return st + " [" + String(repeating: "#", count: bars) + String(repeating: "-", count: 10 - bars) + "]"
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
        guard interactive else { return }
        let secs = ring.w.load(ordering: .relaxed) / Int(rate)
        let line = String(format: "\u{1B}[?25l\r\u{1B}[2K\u{1B}[31m●\u{1B}[0m REC %02d:%02d:%02d  mic %@  sys %@  [m]ic [s]ys [q]uit",
                          secs / 3600, secs / 60 % 60, secs % 60,
                          meter(useMic, shared.micOn, shared.micPeak), meter(useSys, shared.sysOn, shared.sysPeak))
        FileHandle.standardError.write(Data(line.utf8))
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
case "stop": stopCmd()
default: usage()
}
