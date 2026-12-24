import AVFoundation
import Foundation
import Speech
import Synchronization

// Optional transcription. While recording, all speech work happens in a helper process (`audcap _transcribe`): a
// recorder that dies stops recording the meeting, so nothing that could crash or hang may run inside it.
// IOProc -> Tee (ring) -> feeder thread -> pipe -> helper, which appends finished lines to the .txt.

// MARK: - settings

/// Language when none is given: `language` in the config file, else the one named by `transcribe = <lang>`.
func defaultLang() -> String? {
    configValue("language") ?? configValue("transcribe").flatMap { $0 == "on" || $0 == "off" ? nil : $0 }
}

let noLang = "no language: set \"language = <lang>\" in ~/.config/audcap/config or give one (see `audcap langs`)"

/// `transcribe_mode = fast|accurate` for live transcription; nil if it is neither. Files are always accurate.
func liveMode() -> String? {
    let m = configValue("transcribe_mode") ?? "fast"
    return m == "fast" || m == "accurate" ? m : nil
}

let badMode = "transcribe_mode in ~/.config/audcap/config must be fast or accurate"

func stamp(_ s: Double) -> String { let t = Int(max(0, s)); return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) }

// MARK: - recorder: IOProc side

/// Ring of interleaved mic/sys Float32 frames, addressed by the frame's position in the .m4a. One session at a time:
/// main arms it, the IOProc runs it, whoever ends it moves `phase` on. The IOProc never waits, allocates or frees.
final class Tee: @unchecked Sendable {
    static let idle = 0, armed = 1, running = 2, closing = 3, closed = 4, overflow = 5
    let phase = Atomic<Int>(Tee.idle), w = Atomic<Int>(0), r = Atomic<Int>(0)
    let cap: Int
    private(set) var data: UnsafeMutablePointer<Float>? // allocated on first use, kept until exit: the IOProc may hold it
    private(set) var start = -1                         // first frame of the session, set by the IOProc before running
    init(frames: Int) { cap = frames }

    /// Main queue, only when `isFree`.
    func arm() {
        if data == nil { data = .allocate(capacity: cap * 2); data!.initialize(repeating: 0, count: cap * 2) }
        start = -1
        phase.store(Tee.armed, ordering: .releasing)
    }

    var isFree: Bool { let p = phase.load(ordering: .acquiring); return p == Tee.idle || p == Tee.closed || p == Tee.overflow }

    /// Real-time thread: where to write frames wi..<wi+n (then publish with `w`), nil when not transcribing.
    /// A full ring ends the session: skipping audio would shift every later time.
    func begin(_ wi: Int, _ n: Int) -> UnsafeMutablePointer<Float>? {
        switch phase.load(ordering: .acquiring) {
        case Tee.armed:
            start = wi; r.store(wi, ordering: .relaxed); w.store(wi, ordering: .relaxed)
            return phase.compareExchange(expected: Tee.armed, desired: Tee.running, ordering: .acquiringAndReleasing).exchanged ? data : nil
        case Tee.running:
            if wi + n - r.load(ordering: .acquiring) <= cap { return data }
            _ = phase.compareExchange(expected: Tee.running, desired: Tee.overflow, ordering: .acquiringAndReleasing)
        case Tee.closing: phase.store(Tee.closed, ordering: .releasing)
        default: break
        }
        return nil
    }

    /// Main queue: end the session at the IOProc's next callback, or now when the IOProc has been destroyed.
    func close(now: Bool = false) {
        if now {
            if !isFree { phase.store(Tee.closed, ordering: .releasing) }
        } else if !phase.compareExchange(expected: Tee.armed, desired: Tee.closed, ordering: .acquiringAndReleasing).exchanged {
            _ = phase.compareExchange(expected: Tee.running, desired: Tee.closing, ordering: .acquiringAndReleasing)
        }
    }
}

/// The feeder thread: Tee -> pipe. Its blocking writes hold up nobody else.
final class Feeder: @unchecked Sendable {
    let abort = Atomic<Bool>(false), done = Atomic<Bool>(false)

    func start(_ tee: Tee, _ fd: Int32) {
        Thread {
            while tee.phase.load(ordering: .acquiring) == Tee.armed, !self.abort.load(ordering: .relaxed) { usleep(5000) }
            var first = Int64(tee.start)
            if first >= 0, self.send(fd, &first, 8) { self.pump(tee, fd) }
            close(fd) // end of input: the helper writes what is pending and exits
            self.done.store(true, ordering: .releasing)
        }.start()
    }

    private func pump(_ tee: Tee, _ fd: Int32) {
        guard let data = tee.data else { return }
        while !abort.load(ordering: .relaxed) {
            let p = tee.phase.load(ordering: .acquiring), r = tee.r.load(ordering: .relaxed), w = tee.w.load(ordering: .acquiring)
            if p == Tee.overflow { return }
            if r >= w { if p == Tee.closed { return }; usleep(20_000); continue }
            let at = r % tee.cap, n = min(w - r, tee.cap - at)
            if !send(fd, data + at * 2, n * 8) { return }
            tee.r.store(r + n, ordering: .releasing)
        }
    }

    private func send(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Bool {
        var sent = 0
        while sent < n {
            let k = write(fd, p + sent, n - sent)
            if k < 0 && errno == EINTR { continue }
            if k <= 0 { return false }
            sent += k
        }
        return true
    }
}

// MARK: - recorder: control (main queue only)

final class Live {
    let tee: Tee, path: String, sources: String, rate: Int
    var changed: (String?) -> Void = { _ in } // called on every state change, with an event line for non-TTY output if there is one
    private(set) var state = "off" // off | starting | on | stopping | failed
    private(set) var lang = defaultLang(), error: String?
    private var mode: String?         // what the last started transcription got; nil before the first
    private(set) var created = false  // this recording made the .txt (later sessions append to it)
    private(set) var recent: [String] = [] // newest finished lines, for the TTY
    private var pending: (lang: String, mode: String)?
    private var pid: pid_t = 0, out: Int32 = -1, buf: [UInt8] = [], reported: String?
    private var feeder: Feeder?, watch: [DispatchSourceProtocol] = [], deadline: Date?

    init(tee: Tee, path: String, sources: String, rate: Int) {
        self.tee = tee; self.path = path; self.sources = sources; self.rate = rate
    }

    var active: Bool { state == "on" || state == "starting" }
    var json: Any {
        ["state": state, "language": lang ?? NSNull(), "mode": mode ?? NSNull(), "file": created ? path : NSNull(), "error": error ?? NSNull()] as [String: Any]
    }

    func turnOn(_ want: String? = nil) {
        if active, want == nil || want == lang { return }
        turnOff()
        guard #available(macOS 26, *) else { return fail("needs macOS 26") }
        guard let l = want ?? defaultLang() else { return fail(noLang) }
        guard let mode = liveMode() else { return fail(badMode) }
        pending = (l, mode); lang = l; self.mode = mode; error = nil
        set("starting")
        launch()
    }

    func turnOff() {
        pending = nil
        tee.close()
        if pid == 0 { error = nil; return set("off") }
        if state != "stopping" { deadline = Date().addingTimeInterval(10); set("stopping") }
    }

    private func set(_ s: String, _ event: String? = nil) { if s != state || event != nil { state = s; changed(event) } }
    private func fail(_ why: String) { error = why; set("failed", "warning: transcription failed (\(why)), recording continues") }

    /// Every 100 ms: collect output and exits, end a helper that is stuck, start a waiting session.
    func tick() {
        if pid > 0 {
            if tee.phase.load(ordering: .relaxed) == Tee.overflow || deadline.map({ Date() > $0 }) == true { kill(pid, SIGKILL) }
            collect()
        }
        launch()
    }

    /// Start the waiting session once the previous one is completely gone.
    private func launch() {
        guard let p = pending, pid == 0, feeder?.done.load(ordering: .acquiring) ?? true, tee.isFree else { return }
        pending = nil; reported = nil; deadline = nil; buf = []
        var input: [Int32] = [0, 0], output: [Int32] = [0, 0]
        guard pipe(&input) == 0 else { return fail("pipe: \(String(cString: strerror(errno)))") }
        guard pipe(&output) == 0 else { let e = errno; input.forEach { close($0) }; return fail("pipe: \(String(cString: strerror(e)))") }
        _ = fcntl(output[0], F_SETFL, O_NONBLOCK)
        var fa: posix_spawn_file_actions_t?, at: posix_spawnattr_t?
        posix_spawn_file_actions_init(&fa); posix_spawnattr_init(&at)
        defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&at) }
        posix_spawn_file_actions_adddup2(&fa, input[0], 0)
        posix_spawn_file_actions_adddup2(&fa, output[1], 1)
        posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
        // its own session, so Ctrl-C and hangups reach only the recorder; no other descriptors, so it sees end of input
        posix_spawnattr_setflags(&at, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var argv = [exe, "_transcribe", p.lang, p.mode, String(rate), sources, path, created ? "append" : "new"].map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let rc = posix_spawn(&pid, exe, &fa, &at, &argv, environ)
        close(input[0]); close(output[1])
        guard rc == 0 else {
            pid = 0; close(input[1]); close(output[0])
            return fail("cannot start \(exe): \(String(cString: strerror(rc)))")
        }
        out = output[0]
        tee.arm()
        feeder = Feeder(); feeder!.start(tee, input[1])
        let exits = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        exits.setEventHandler { [unowned self] in collect() }
        exits.resume(); watch = [exits]
    }

    /// Helper output: "ready", "error <why>", "line <text>". Then, if it has exited, settle the session.
    private func collect() {
        guard pid > 0 else { return }
        var st: Int32 = 0
        let gone = waitpid(pid, &st, WNOHANG) == pid // before the last read, so nothing it wrote is missed
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true { let k = read(out, &chunk, chunk.count); if k <= 0 { break }; buf += chunk[..<k] }
        while let nl = buf.firstIndex(of: 10) {
            let l = String(decoding: buf[..<nl], as: UTF8.self)
            buf.removeSubrange(...nl)
            if l == "ready" {
                created = true
                if state == "starting" { set("on", "transcribing to \(path) (\(lang ?? "?"))") }
            } else if l.hasPrefix("line ") { recent = (recent + [String(l.dropFirst(5))]).suffix(3) }
            else if l.hasPrefix("error ") { reported = String(l.dropFirst(6)) }
        }
        guard gone else { return }
        let behind = tee.phase.load(ordering: .relaxed) == Tee.overflow
        pid = 0; close(out); watch.forEach { $0.cancel() }; watch = []
        feeder?.abort.store(true, ordering: .relaxed)
        tee.close()
        if pending != nil { return } // already asked to start again: launch() follows
        if st == 0 && !active { if state == "stopping" { set("off", "transcription off") }; return }
        fail(behind ? "fell more than \(tee.cap / rate) s behind" : reported
             ?? (st & 0x7f == SIGKILL && deadline != nil ? "did not finish its last lines" : st & 0x7f != 0 ? "helper crashed, signal \(st & 0x7f)" : "helper exited early"))
    }

    /// The recording is closed and the IOProc gone: give the helper up to `seconds` for its last lines.
    /// false = still at it; it finishes alone.
    func finish(_ seconds: Double) -> Bool {
        pending = nil
        tee.close(now: true)
        guard pid > 0 else { return true }
        state = "stopping"
        let end = Date().addingTimeInterval(seconds)
        while pid > 0 { collect(); if Date() > end { return false }; usleep(10_000) }
        return true
    }
}

// MARK: - control: `audcap txt on|off|toggle`

/// The recorder has no signals left that carry meaning, and `on` has an argument: the request goes in a file, SIGURG says
/// "look" (a recorder without this feature ignores SIGURG). The recorder removes the file once its state reflects the request.
let requestPath = NSTemporaryDirectory() + "audcap.txt.request"

func txtCmd(_ args: [String]) {
    guard let action = args.first, ["on", "off", "toggle"].contains(action) else { usage() }
    let lang = langOption(args.dropFirst())
    let p = runningRecorder()
    guard let cur = p.txt else { die("this recording was started by an audcap without transcription") }
    let on = action == "on" || (action == "toggle" && cur == "0")
    do { try (on ? "on \(lang ?? "")" : "off").write(toFile: requestPath, atomically: true, encoding: .utf8) } catch { die("cannot write \(requestPath): \(error.localizedDescription)") }
    kill(p.pid, SIGURG)
    var state = "", why = ""
    for i in 0..<750 { // up to 15 s: loading a model, or the last lines of a long sentence
        usleep(20_000)
        if access(requestPath, F_OK) == 0 { if i > 150 { break }; continue }
        guard let t = liveState(p.pid)?["transcript"] as? [String: Any] else { continue }
        state = t["state"] as? String ?? ""; why = t["error"] as? String ?? ""
        if state == (on ? "on" : "off") { print("txt \(state)"); return }
        if state == "failed" { die("transcription failed: \(why)") }
    }
    unlink(requestPath)
    die("recorder did not confirm txt change\(state.isEmpty ? "" : " (txt is \(state))")")
}

/// Recorder side of the above.
func takeRequest(_ live: Live) {
    guard let s = try? String(contentsOfFile: requestPath, encoding: .utf8) else { return }
    let w = s.split(separator: " ").map(String.init)
    if w.first == "on" { live.turnOn(w.count > 1 ? w[1] : nil) } else if w.first == "off" { live.turnOff() }
}

func langOption(_ args: ArraySlice<String>) -> String? {
    if args.isEmpty { return nil }
    guard args.count == 2, args.first == "--lang", let l = args.last, !l.isEmpty, !l.contains(" ") else { usage() }
    return l
}

// MARK: - speech (helper process, `transcribe`, `langs`)

struct Failure: LocalizedError { let errorDescription: String?; init(_ s: String) { errorDescription = s } }

/// Runs `body` off the main thread and exits when it ends; `report` gets the reason if it throws.
func runAsync(_ report: @escaping @Sendable (String) -> Never, _ body: @escaping @Sendable () async throws -> Void) -> Never {
    Task.detached { do { try await body(); exit(0) } catch { report(error.localizedDescription) } }
    dispatchMain()
}

@available(macOS 26, *)
func findLocale(_ lang: String) async throws -> Locale {
    guard let l = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: lang)) else {
        throw Failure("\(lang) is not a supported language (see `audcap langs`)")
    }
    return l
}

/// A transcriber whose model is installed, or a Failure that says how to get it. Never downloads.
@available(macOS 26, *)
func makeTranscriber(_ lang: String, _ mode: String) async throws -> SpeechTranscriber {
    let locale = try await findLocale(lang)
    let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: mode == "fast" ? [.fastResults] : [], attributeOptions: [.audioTimeRange])
    // nil means ready; AssetInventory.status says "supported" for a model that is installed but not yet used by this program
    if try await AssetInventory.assetInstallationRequest(supporting: [t]) != nil {
        let id = locale.identifier(.bcp47)
        throw Failure("the \(id) model is not installed, run: audcap langs add \(id)")
    }
    return t
}

/// Finished lines as they come: seconds of the first word, and the text on one line.
@available(macOS 26, *)
func eachLine(_ t: SpeechTranscriber, _ body: (Double, String) throws -> Void) async throws {
    for try await r in t.results where r.isFinal {
        let s = String(r.text.characters).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let start = r.text.runs.lazy.compactMap { $0.audioTimeRange }.first?.start ?? r.range.start
        if !s.isEmpty { try body(start.seconds, s) }
    }
}

/// `audcap _transcribe <lang> <mode> <rate> <sources> <out.txt> <new|append>`: stdin is the first frame's position
/// (Int64), then interleaved mic/sys Float32. Ends at end of input only.
func transcribeHelper(_ a: [String]) -> Never {
    for s in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { signal(s, SIG_IGN) }
    @Sendable func tell(_ s: String) { let d = Array((s + "\n").utf8); _ = write(1, d, d.count) }
    guard #available(macOS 26, *), a.count == 6, let rate = Double(a[2]) else { usage() }
    let sources = a[3].split(separator: ",").map(String.init)
    runAsync({ tell("error \($0)"); exit(1) }) {
        try await transcribeLive(lang: a[0], mode: a[1], rate: rate, sources: sources, path: a[4], append: a[5] == "append", tell: tell)
    }
}

@available(macOS 26, *)
func transcribeLive(lang: String, mode: String, rate: Double, sources: [String], path: String, append: Bool, tell: @escaping @Sendable (String) -> Void) async throws {
    // One analyzer per source: an analyzer takes one input, and mixing loses speech.
    var ts: [SpeechTranscriber] = []
    for _ in sources { ts.append(try await makeTranscriber(lang, mode)) }
    guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: ts) else { throw Failure("no audio format for \(lang)") }
    let analyzers = ts.map { SpeechAnalyzer(modules: [$0], options: .init(priority: .utility, modelRetention: .whileInUse)) }
    // shortcut: unbounded, so an engine that stalls for good costs 64 KB/s; cap it if that is ever seen
    let inputs = sources.map { _ in AsyncStream<AnalyzerInput>.makeStream() }
    for (an, input) in zip(analyzers, inputs) { try await an.prepareToAnalyze(in: fmt); try await an.start(inputSequence: input.stream) }

    var first: Int64 = 0
    guard read(0, &first, 8) == 8 else { return } // turned off before any audio
    let offset = Double(first) / rate
    let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | (append ? 0 : O_EXCL), 0o644)
    if fd < 0 { throw Failure(errno == EEXIST ? "\(path) already exists" : "cannot write \(path): \(String(cString: strerror(errno)))") }
    @Sendable func add(_ s: String) throws { // one write per line, so a line is there whole or not at all
        let d = Array((s + "\n").utf8)
        if write(fd, d, d.count) != d.count { throw Failure("cannot write \(path): \(String(cString: strerror(errno)))") }
    }
    try add("# \(ts[0].selectedLocales[0].identifier(.bcp47)), \(sources.joined(separator: " and ")), from \(stamp(offset))")
    tell("ready")

    let end = Mutex(offset)
    Thread { // blocking reads stay off Swift's thread pool
        let src = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!, chunk = Int(rate / 10)
        let mono16 = AVAudioFormat(standardFormatWithSampleRate: EchoCanceller.rate, channels: 1)!
        func converter(_ a: AVAudioFormat, _ b: AVAudioFormat) -> AVAudioConverter { let c = AVAudioConverter(from: a, to: b)!; c.primeMethod = .none; return c }
        func convert(_ c: AVAudioConverter, _ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
            let o = AVAudioPCMBuffer(pcmFormat: c.outputFormat, frameCapacity: AVAudioFrameCount(Double(b.frameLength) * c.outputFormat.sampleRate / c.inputFormat.sampleRate) + 64)!
            var used = false, err: NSError?
            c.convert(to: o, error: &err) { _, st in
                if used { st.pointee = .noDataNow; return nil }
                used = true; st.pointee = .haveData; return b
            }
            return o
        }
        func pcm(_ f: AVAudioFormat, _ s: [Float]) -> AVAudioPCMBuffer {
            let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(max(1, s.count)))!
            b.frameLength = AVAudioFrameCount(s.count)
            for (i, v) in s.enumerated() { b.floatChannelData![0][i] = v }
            return b
        }
        func floats(_ b: AVAudioPCMBuffer) -> [Float] { Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))) }
        // the speakers' sound is taken out of the mic only when there is a sys track to know it by
        let echo = sources.contains("mic") && sources.contains("sys") ? EchoCanceller() : nil
        let toEcho = [converter(src, mono16), converter(src, mono16)] // mic, sys
        let convs = sources.map { converter($0 == "mic" && echo != nil ? mono16 : src, fmt) }
        func feed(_ i: Int, _ b: AVAudioPCMBuffer) {
            if b.frameLength == 0 { return }
            let o = convert(convs[i], b)
            if o.frameLength > 0 { inputs[i].continuation.yield(AnalyzerInput(buffer: o)) }
        }
        var buf = [Float](repeating: 0, count: chunk * 2), total = 0
        while true {
            var got = 0
            while got < chunk * 8 {
                let k = buf.withUnsafeMutableBytes { read(0, $0.baseAddress! + got, chunk * 8 - got) }
                if k <= 0 { break }
                got += k
            }
            let n = got / 8
            if n == 0 { break }
            let both = [0, 1].map { c in pcm(src, (0..<n).map { buf[$0 * 2 + c] }) } // mic, sys
            for (i, s) in sources.enumerated() {
                if s == "mic", let echo {
                    feed(i, pcm(mono16, echo.push(mic: floats(convert(toEcho[0], both[0])), sys: floats(convert(toEcho[1], both[1])))))
                } else { feed(i, both[s == "mic" ? 0 : 1]) }
            }
            total += n
        }
        if let echo, let i = sources.firstIndex(of: "mic") { feed(i, pcm(mono16, echo.finish())) }
        end.withLock { $0 += Double(total) / rate }
        alarm(60) // a wedged engine must not leave this process behind
        inputs.forEach { $0.continuation.finish() }
    }.start()

    try await withThrowingTaskGroup(of: Void.self) { g in
        for (i, t) in ts.enumerated() {
            let an = analyzers[i], source = sources[i]
            g.addTask { try await eachLine(t) { at, s in let l = "\(stamp(offset + at)) \(source): \(s)"; try add(l); tell("line \(l)") } }
            g.addTask { try await an.finalizeAndFinishThroughEndOfInput() }
        }
        try await g.waitForAll()
    }
    try add("# end \(stamp(end.withLock { $0 }))")
}

/// `audcap transcribe <file> [--lang <lang>]`: the whole file to <name>.txt. The .txt appears only when complete.
func transcribeCmd(_ args: [String]) -> Never {
    guard let path = args.first, !path.hasPrefix("-") else { usage() }
    let given = langOption(args.dropFirst())
    guard #available(macOS 26, *) else { die("transcription needs macOS 26") }
    guard let lang = given ?? defaultLang() else { die(noLang) }
    let url = URL(fileURLWithPath: path).standardizedFileURL, out = url.deletingPathExtension().path + ".txt"
    if let p = readPidFile(), URL(fileURLWithPath: p.path).resolvingSymlinksInPath() == url.resolvingSymlinksInPath(), alive(p.pid) { die("\(url.path) is still being recorded") } // it can be read, but not whole
    if FileManager.default.fileExists(atPath: out) { die("\(out) already exists") }
    runAsync({ die($0) }) {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch {
            throw Failure(FileManager.default.fileExists(atPath: url.path) ? "cannot read \(url.path) as audio (unfinished or damaged?)" : "\(url.path) does not exist")
        }
        let t = try await makeTranscriber(lang, "accurate"), an = SpeechAnalyzer(modules: [t])
        let collected = Task {
            var lines = ["# \(t.selectedLocales[0].identifier(.bcp47)), \(url.lastPathComponent), from \(stamp(0))"]
            try await eachLine(t) { lines.append("\(stamp($0)) \($1)") }
            return lines
        }
        if let last = try await an.analyzeSequence(from: file) { try await an.finalizeAndFinish(through: last) } else { await an.cancelAndFinishNow() }
        let lines = try await collected.value + ["# end \(stamp(Double(file.length) / file.fileFormat.sampleRate))"]
        do { try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: out), options: .withoutOverwriting) } catch {
            throw Failure("cannot write \(out): \(error.localizedDescription)")
        }
        print(out)
    }
}

/// `audcap langs`: languages, * = installed. `audcap langs add <lang>`: download the model.
func langsCmd(_ args: [String]) -> Never {
    guard args.isEmpty || (args.count == 2 && args[0] == "add") else { usage() }
    guard #available(macOS 26, *) else { die("transcription needs macOS 26") }
    runAsync({ die($0) }) {
        guard let lang = args.last else {
            let have = Set(await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) })
            for l in await SpeechTranscriber.supportedLocales.map({ $0.identifier(.bcp47) }).sorted() {
                print("\(have.contains(l) ? "*" : " ") \(l)  \(Locale.current.localizedString(forIdentifier: l) ?? "")")
            }
            return
        }
        let locale = try await findLocale(lang), id = locale.identifier(.bcp47)
        // macOS lets a program hold a few languages; asking for one more fails until one is given up
        let held = await AssetInventory.reservedLocales
        if held.count >= AssetInventory.maximumReservedLocales, !held.contains(where: { $0.identifier(.bcp47) == id }), let old = held.first {
            await AssetInventory.release(reservedLocale: old)
            elog("gave up \(old.identifier(.bcp47)) to make room (at most \(AssetInventory.maximumReservedLocales) languages)")
        }
        let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
            let p = req.progress
            let show = Task { while true { try await Task.sleep(for: .seconds(1)); elog("downloading \(id) \(Int(p.fractionCompleted * 100))%") } }
            defer { show.cancel() }
            try await req.downloadAndInstall()
        }
        print("\(id) installed")
    }
}
