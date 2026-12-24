import AVFoundation
import Synchronization

// MARK: - lock-free SPSC ring of mono Float32 (RT thread -> writer thread)

final class Ring: @unchecked Sendable {
    let cap: Int
    let data: UnsafeMutablePointer<Float>
    let w = Atomic<Int>(0), r = Atomic<Int>(0) // monotonic frame counters
    init(frames: Int) { cap = frames; data = .allocate(capacity: frames); data.initialize(repeating: 0, count: frames) }
}

// MARK: - ring -> AAC -> .m4a, on a thread of its own

/// The .m4a is written as a fragmented one: every `every` seconds it gets a piece that describes itself, so what a
/// recorder leaves when it is killed plays up to its last piece. Closing it only appends one index over everything and
/// then switches the header to it (an ordinary .m4a from then on); no audio is copied, and it plays at each step.
final class Writer: @unchecked Sendable {
    static let every = 2.0
    private let file: AVAssetWriter, input: AVAssetWriterInput, pcm: AVAudioFormat, ring: Ring
    private let stopFlag = Atomic<Bool>(false), closed = Atomic<Bool>(false), done = DispatchSemaphore(value: 0)
    let failed = Atomic<Bool>(false)
    private var error: Error?

    init(url: URL, rate: Double, bitrate: Int, ring: Ring) throws {
        self.ring = ring
        let aac: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: bitrate]
        let pcm = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        self.pcm = pcm
        file = try AVAssetWriter(outputURL: url, fileType: .m4a)
        // AVAssetWriter silently changes a bit rate it can't use and traps on a sample rate it can't use: ask first
        let encoder = AVAudioFormat(settings: aac).flatMap { AVAudioConverter(from: pcm, to: $0) }
        encoder?.bitRate = bitrate
        guard encoder?.bitRate == bitrate, file.canApply(outputSettings: aac, forMediaType: .audio) else { throw Failure("the AAC encoder does not take this") }
        file.movieFragmentInterval = CMTime(seconds: Self.every, preferredTimescale: 1000)
        file.initialMovieFragmentInterval = CMTime(seconds: 0.5, preferredTimescale: 1000)
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
        input.expectsMediaDataInRealTime = true
        file.add(input)
        guard file.startWriting() else { throw file.error ?? Failure("unknown error") }
        file.startSession(atSourceTime: .zero)
    }

    func start() {
        Thread { self.run() }.start()
        // AVAssetWriter hands each piece to the drive, which may keep it in its cache: a power cut needs this too.
        // Not on the writer's thread, a slow drive must not fill the ring.
        Thread { while !self.closed.load(ordering: .relaxed) { usleep(UInt32(Self.every * 1e6)); self.flush() } }.start()
    }

    func finish() -> Error? { stopFlag.store(true, ordering: .releasing); done.wait(); return error }

    private func flush() {
        let fd = open(file.outputURL.path, O_RDONLY)
        if fd >= 0 { _ = fcntl(fd, F_FULLFSYNC); close(fd) }
    }

    private func run() {
        while true {
            let stopping = stopFlag.load(ordering: .acquiring)
            drain()
            if stopping || failed.load(ordering: .relaxed) { break }
            usleep(20_000)
        }
        if file.status == .writing {
            input.markAsFinished()
            let end = DispatchSemaphore(value: 0)
            file.finishWriting { end.signal() }
            end.wait()
        }
        if file.status != .completed, error == nil { error = file.error ?? Failure("unknown error") }
        closed.store(true, ordering: .relaxed)
        flush()
        done.signal()
    }

    private func drain() {
        while true {
            let r = ring.r.load(ordering: .relaxed), w = ring.w.load(ordering: .acquiring)
            let at = r % ring.cap, n = min(w - r, 8192, ring.cap - at)
            if n == 0 { return }
            do { try append(ring.data + at, n, r) } catch { self.error = error; failed.store(true, ordering: .relaxed); return }
            ring.r.store(r + n, ordering: .releasing)
        }
    }

    /// `n` frames, the first of them frame `pos` of the recording.
    private func append(_ data: UnsafePointer<Float>, _ n: Int, _ pos: Int) throws {
        while !input.isReadyForMoreMediaData, file.status == .writing { usleep(5000) }
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n * 4, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: n * 4, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block, CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: n * 4) == noErr else { throw Failure("out of memory") }
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: pcm.formatDescription, sampleCount: n,
                                                            presentationTimeStamp: CMTime(value: Int64(pos), timescale: Int32(pcm.sampleRate)),
                                                            packetDescriptions: nil, sampleBufferOut: &sample)
        guard let sample else { throw Failure("no sample buffer") }
        if file.status != .writing || !input.append(sample) { throw file.error ?? Failure("unknown error") }
    }
}
