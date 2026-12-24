// The recorder's Writer with generated input, as fast as it takes it. Built by test/crash.sh.
// Usage: writer <out.m4a> <seconds> [rate] [bitrate]     prints "finishing", then how long closing the file took
import Foundation

struct Failure: LocalizedError { let errorDescription: String?; init(_ s: String) { errorDescription = s } }

let a = CommandLine.arguments, rate = a.count > 3 ? Double(a[3])! : 48000, total = Int(Double(a[2])! * rate)
let ring = Ring(frames: Int(rate) * 4)
do {
    let writer = try Writer(url: URL(fileURLWithPath: a[1]), rate: rate, bitrate: a.count > 4 ? Int(a[4])! : 64000, ring: ring)
    writer.start()
    var pos = 0, noise: UInt32 = 1
    while pos < total, !writer.failed.load(ordering: .relaxed) {
        let n = min(4800, total - pos)
        while pos + n - ring.r.load(ordering: .acquiring) > ring.cap, !writer.failed.load(ordering: .relaxed) { usleep(200) }
        for i in pos..<pos + n {
            noise = noise &* 1_664_525 &+ 1_013_904_223
            ring.data[i % ring.cap] = 0.3 * sin(Float(i % Int(rate)) / Float(rate) * 2 * .pi * 440) + Float(noise >> 16) / 65536 * 0.05
        }
        pos += n
        ring.w.store(pos, ordering: .releasing)
    }
    while ring.r.load(ordering: .acquiring) < pos, !writer.failed.load(ordering: .relaxed) { usleep(1000) }
    print("finishing"); fflush(stdout)
    let t = Date(), err = writer.finish()
    print(String(format: "closed in %.3f s", Date().timeIntervalSince(t)))
    if let err { print("error: \(err.localizedDescription)"); exit(1) }
} catch { print("error: \(error.localizedDescription)"); exit(1) }
