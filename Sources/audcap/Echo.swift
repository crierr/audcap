import Accelerate

/// Takes what the speakers put into the mic out of the mic signal, for the speech engine only. 16 kHz mono in and out.
///
/// 1. An adaptive filter (a frequency-domain Kalman filter, which keeps its shape while somebody talks over the
///    speakers) learns the way from `sys` to `mic` and subtracts it. It runs `ahead` blocks in front of the output, so
///    the first words are already filtered with what they taught it.
/// 2. Small speakers distort, so about a tenth of the echo stays and the engine still reads it. Each frequency is turned
///    down by the echo expected to be left there, and while nothing but that is left the output is silence.
/// Doubt keeps the sound: before the echo is learned, or with no echo at all (headphones), the mic passes.
final class EchoCanceller {
    static let rate = 16000.0
    // tuned on speech played in a real room (laptop speakers, USB desk mic)
    private let B = 256, N = 512          // 16 ms blocks
    private let parts = 16                // echo up to 256 ms after the sound left for the speakers
    private let ahead = 30                // blocks the filter learns in front of the output
    private let keep: Float = 0.997       // how slowly the path may change, per block
    private let leak: Float = 0.2         // share of the echo's power that subtracting may leave
    private let decay: Float = 0.75       // and how that share dies away in the room, per block
    private let speech: Float = 3         // dB above the expected rest, mean over the bands, that is somebody talking
    private let before = 20, after = 20   // blocks let through around that
    private let fade: Float = 0.985       // memory of how well the prediction fits, per block
    private let quiet: Float = 1e-5       // band power that counts as nothing (about -74 dBFS)
    private let bands: [Range<Int>]

    private typealias V = [Float]
    private let fwd = vDSP_DFT_zop_CreateSetup(nil, 512, .FORWARD)!, inv = vDSP_DFT_zop_CreateSetup(nil, 512, .INVERSE)!
    private let zero = V(repeating: 0, count: 512), window = (0..<512).map { sqrt(0.5 - 0.5 * cos(2 * Float.pi * Float($0) / 512)) }
    private let half = 257                                // bins kept: the rest of a real signal's spectrum mirrors them
    private typealias P = UnsafeMutablePointer<Float>     // rows of `half`, flat: this is where the time goes
    private let xr: P, xi: P                              // spectra of the last sys blocks, newest in row `head`
    private let hr: P, hi: P, unsure: P                   // the learned path, one row per block of delay; its error
    private let rows: Int
    private var head = 0, noise: V                        // power of what the filter does not explain
    private var match: Float = 0, size: Float = 0         // how much of the predicted echo is really there
    private var lastX: V, lastE: V, lastY: V, tail: V, echo: V
    private var mics: [V] = []                            // blocks the filter has seen, output still to come
    private var held: [V] = [], open: [Bool] = [], scores: [Float] = [], hang = 0
    private var restM: V = [], restX: V = [], skip: Int, taken = 0, given = 0

    init() {
        let edges = [200, 300, 400, 510, 630, 770, 920, 1080, 1270, 1480, 1720, 2000, 2320, 2700, 3150, 3700, 4400].map { $0 * 512 / 16000 }
        bands = zip(edges, edges.dropFirst()).map { $0..<$1 }
        let block = V(repeating: 0, count: 256)
        rows = parts + ahead
        func alloc(_ n: Int) -> P { let p = P.allocate(capacity: n * 257); p.initialize(repeating: 0, count: n * 257); return p }
        xr = alloc(rows); xi = alloc(rows); hr = alloc(parts); hi = alloc(parts); unsure = alloc(parts)
        for p in 0..<parts { (unsure + p * half).update(repeating: Self.fresh(p), count: half) }
        noise = zero; echo = zero; lastX = block; lastE = block; lastY = block; tail = block
        skip = (ahead + before + 1) * 256
    }
    deinit { vDSP_DFT_DestroySetup(fwd); vDSP_DFT_DestroySetup(inv); [xr, xi, hr, hi, unsure].forEach { $0.deallocate() } }

    /// Same number of samples each. Returns what is finished; all calls and `finish` together return as many as they got.
    func push(mic: [Float], sys: [Float]) -> [Float] {
        restM += mic; restX += sys; taken += mic.count
        var out: V = [], i = 0
        while restM.count - i >= B {
            out += block(V(restM[i..<i + B]), V(restX[i..<i + B])); i += B
        }
        restM.removeFirst(i); restX.removeFirst(i)
        let s = min(skip, out.count)
        skip -= s; out.removeFirst(s); given += out.count
        return out
    }

    func finish() -> [Float] {
        let missing = taken - given, z = V(repeating: 0, count: (ahead + before + 2) * B)
        return V(push(mic: z, sys: z).prefix(missing))
    }

    private func fft(_ r: V, _ i: V, _ s: OpaquePointer) -> (V, V) {
        var a = zero, b = zero
        vDSP_DFT_Execute(s, r, i, &a, &b)
        return (a, b)
    }

    /// Back to samples from the lower half of the spectrum.
    private func samples(_ r: V, _ i: V) -> V {
        var r = r, i = i
        for k in 1..<B { r[N - k] = r[k]; i[N - k] = -i[k] }
        return vDSP.multiply(1 / Float(N), fft(r, i, inv).0)
    }

    /// The echo in the block `back` blocks before the newest, by the path as known now.
    private func predict(_ back: Int) -> V {
        var yr = zero, yi = zero
        yr.withUnsafeMutableBufferPointer { yr in yi.withUnsafeMutableBufferPointer { yi in
            for p in 0..<parts {
                let q = (head + p + back) % rows * half, a = hr + p * half, b = hi + p * half, c = xr + q, d = xi + q
                for k in 0..<half { yr[k] += a[k] * c[k] - b[k] * d[k]; yi[k] += a[k] * d[k] + b[k] * c[k] }
            }
        } }
        return V(samples(yr, yi)[B...])
    }

    /// `unsure` for a path nothing is known about, `p` blocks of delay.
    private static func fresh(_ p: Int) -> Float { 0.1 * exp(-0.1 * Float(p)) }

    private func learn(_ m: V) {
        let y = predict(0)
        // y was made without having seen m: with a real echo m holds all of it, with an imagined one (headphones) nothing
        match = fade * match + vDSP.dot(m, y); size = fade * size + vDSP.sumOfSquares(y)
        let (er, ei) = fft(V(repeating: 0, count: B) + vDSP.subtract(m, y), zero, fwd), keep2 = keep * keep
        var d = zero, gr = zero, gi = zero
        for k in 0..<half { noise[k] = 0.9 * noise[k] + 0.1 * (er[k] * er[k] + ei[k] * ei[k]); d[k] = 2 * noise[k] + 1e-6 }
        d.withUnsafeMutableBufferPointer { d in
            for p in 0..<parts {
                let q = (head + p) % rows * half, a = xr + q, b = xi + q, u = unsure + p * half, r = hr + p * half, i = hi + p * half
                let least = 0.03 * Self.fresh(p) // never quite sure: silence would wear `unsure` down to nothing, and the next sound teach nothing
                for k in 0..<half {
                    u[k] = keep2 * u[k] + (1 - keep2) * max(least, r[k] * r[k] + i[k] * i[k])
                    d[k] += u[k] * (a[k] * a[k] + b[k] * b[k])
                }
            }
        }
        for p in 0..<parts {
            let q = (head + p) % rows * half, a = xr + q, b = xi + q, u = unsure + p * half
            gr.withUnsafeMutableBufferPointer { gr in gi.withUnsafeMutableBufferPointer { gi in
            er.withUnsafeBufferPointer { er in ei.withUnsafeBufferPointer { ei in d.withUnsafeBufferPointer { d in
                for k in 0..<half {
                    let mu = u[k] / d[k]
                    gr[k] = mu * (a[k] * er[k] + b[k] * ei[k]); gi[k] = mu * (a[k] * ei[k] - b[k] * er[k])
                    u[k] *= max(0, 1 - 0.5 * mu * (a[k] * a[k] + b[k] * b[k]))
                }
            } } } } }
            let g = samples(gr, gi)[..<B] + V(repeating: 0, count: B) // a row holds B samples of the path: drop what wrapped around
            let (cr, ci) = fft(V(g), zero, fwd)
            vDSP_vadd(hr + p * half, 1, cr, 1, hr + p * half, 1, vDSP_Length(half))
            vDSP_vadd(hi + p * half, 1, ci, 1, hi + p * half, 1, vDSP_Length(half))
        }
    }

    /// One block in, the block `skip` samples earlier out.
    private func block(_ mic: V, _ sys: V) -> V {
        let m = mic.map { $0.isFinite ? $0 : 0 }, x = sys.map { $0.isFinite ? $0 : 0 }
        head = (head + rows - 1) % rows
        let (r, i) = fft(lastX + x, zero, fwd); lastX = x
        (xr + head * half).update(from: r, count: half); (xi + head * half).update(from: i, count: half)
        if m.contains(where: { $0 != 0 }) { learn(m) } // a muted mic says nothing about the room
        mics.append(m)
        let now = mics.count > ahead ? mics.removeFirst() : V(repeating: 0, count: B)

        let real = size > 0 ? min(1, max(0, match / size)) : 0
        let y = now.contains(where: { $0 != 0 }) ? predict(ahead).map { $0 * real } : V(repeating: 0, count: B) // nothing to take it out of
        let e = (0..<B).map { now[$0] - y[$0] }
        var (er, ei) = fft(vDSP.multiply(lastE + e, window), zero, fwd)
        let (yr, yi) = fft(vDSP.multiply(lastY + y, window), zero, fwd)
        lastE = e; lastY = y
        var power = zero
        for k in 0..<half { power[k] = er[k] * er[k] + ei[k] * ei[k]; echo[k] = max(yr[k] * yr[k] + yi[k] * yi[k], decay * echo[k]) }
        var silent = true // the speakers, that is
        let score = bands.reduce(Float(0)) { s, b in
            let w = quiet * Float(b.count), left = leak * echo[b].reduce(0, +)
            if left > w { silent = false }
            return s + max(0, 10 * log10((power[b].reduce(0, +) + w) / (left + w)))
        } / Float(bands.count)
        for k in 0..<half { let g = max(0, 1 - leak * echo[k] / (power[k] + 1e-9)); er[k] *= g; ei[k] *= g }
        let o = vDSP.multiply(samples(er, ei), window)
        held.append(vDSP.add(tail, o[..<B]))
        tail = V(o[B...])

        scores = (scores + [score]).suffix(4)
        if scores.reduce(0, +) / 4 > speech { hang = after + 1; for j in open.indices { open[j] = true } }
        open.append(hang > 0 || silent); hang = max(0, hang - 1)
        if held.count <= before { return V(repeating: 0, count: B) }
        let pass = open.removeFirst(), f = held.removeFirst()
        return pass ? f : V(repeating: 0, count: B)
    }
}
