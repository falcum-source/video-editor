import Foundation

// Lining recordings up by their sound (PluralEyes, Premiere's "Synchronize → Audio"): an external microphone and the
// camera, or the angles of a multicam shoot. Two stages:
// 1. Coarse: each sound's loudness every 10 ms, in dB with its slow drift taken out (so a quieter, more distant
//    or differently coloured recording still matches), cross-correlated over every lag with FFTs, each lag
//    scored by the Pearson correlation over the overlap.
// 2. Fine: the samples themselves, around that lag (±15 ms), over up to three stretches of a few seconds,
//    correlated directly and the peak placed between samples. Its sign is ignored, so a microphone wired the
//    other way round still lines up.
// The confidence says how clearly the best lag stands out from the next best (≥ 0.25 s away): music with a
// steady beat, or two recordings of different events, give a low one.

/// Where one recording sits against another.
public struct AudioSyncResult: Hashable, Sendable {
    /// Where the other recording's start is in the reference's own time (negative: it started earlier).
    public var offset: Time
    /// 0…1: how sure the match is. Under ~0.3, don't trust it.
    public var confidence: Double
    /// The coarse stage's best correlation (−1…1).
    public var correlation: Double

    public init(offset: Time, confidence: Double, correlation: Double) {
        self.offset = offset; self.confidence = confidence; self.correlation = correlation
    }

    /// Below this the interface should ask before applying.
    public static let trustworthy = 0.3
}

public enum AudioSync {
    /// The loudness curve's rate for the coarse stage.
    public static let envelopeRate = 100.0

    /// Where `other` starts in `reference`'s time. `maxLag`: the furthest apart they can be (nil: any). nil when
    /// either is silent or too short (under a second of overlap is never considered).
    public static func offset(of other: AnalysisSignal, against reference: AnalysisSignal,
                              maxLag: Time? = nil) -> AudioSyncResult? {
        guard !other.isEmpty, !reference.isEmpty else { return nil }
        let ref = envelope(reference), oth = envelope(other)
        guard ref.count >= 4, oth.count >= 4 else { return nil }
        let shorter = min(ref.count, oth.count)
        let minOverlap = max(Int(envelopeRate), min(Int(5 * envelopeRate), shorter / 2))
        let bound = maxLag.map { Int(($0.seconds * envelopeRate).rounded(.up)) }
        let scores = pearsonByLag(ref, oth, minOverlap: min(minOverlap, shorter))
        // Each lag judged by how unlikely its correlation is by chance for its overlap (Fisher's z × √n), so a
        // high correlation over a short overlap at the edges doesn't beat a good one over the whole recording.
        func overlap(_ lag: Int) -> Int { min(oth.count, ref.count - lag) - max(0, -lag) }
        var best: (lag: Int, r: Double, sig: Double)?
        var significance = [Double](repeating: -.infinity, count: scores.count)
        for (i, r) in scores.enumerated() where r.isFinite {
            let lag = i - (oth.count - 1)
            if let bound, abs(lag) > bound { continue }
            let sig = atanh(min(max(r, -0.999999), 0.999999)) * Double(overlap(lag)).squareRoot()
            significance[i] = sig
            if best == nil || sig > best!.sig { best = (lag, r, sig) }
        }
        guard let coarse = best, coarse.sig > 0 else { return nil }
        let away = Int(0.25 * envelopeRate)
        var second = 0.0
        for (i, sig) in significance.enumerated() where sig.isFinite {
            if abs(i - (oth.count - 1) - coarse.lag) > away { second = max(second, sig) }
        }
        let confidence = confidenceFrom(r: coarse.r, best: coarse.sig, second: second)
        // The fine stage, on the samples (at the lower of the two rates if they differ: the reference's samples are
        // read at the other's rate by index, so they must match; the app reads both at the same rate).
        var seconds = Double(coarse.lag) / envelopeRate
        if reference.sampleRate == other.sampleRate,
           let fine = fineLag(reference.samples, other.samples, around: Int((seconds * other.sampleRate).rounded()),
                              radius: Int((0.015 * other.sampleRate).rounded(.up)), rate: other.sampleRate) {
            seconds = fine / other.sampleRate
        }
        return AudioSyncResult(offset: Time(seconds: seconds), confidence: confidence, correlation: coarse.r)
    }

    /// Several recordings against the first: one result per recording (the first is zero, sure).
    public static func offsets(_ signals: [AnalysisSignal], maxLag: Time? = nil) -> [AudioSyncResult?] {
        guard let reference = signals.first else { return [] }
        return signals.enumerated().map { i, s in
            i == 0 ? AudioSyncResult(offset: .zero, confidence: 1, correlation: 1) : offset(of: s, against: reference, maxLag: maxLag)
        }
    }

    /// The best lag's correlation (how alike the sounds are there), times how far its significance stands above
    /// the next best lag's: twice as significant or more counts fully.
    static func confidenceFrom(r: Double, best: Double, second: Double) -> Double {
        guard best > 0, r > 0 else { return 0 }
        let distinct = (best - max(0, second)) / best
        return min(1, max(0, r * min(1, 2 * distinct)))
    }

    /// The loudness every 10 ms in dB (−80 floor), minus its average over the second around it.
    public static func envelope(_ s: AnalysisSignal) -> [Float] {
        let hop = max(1, Int((s.sampleRate / envelopeRate).rounded()))
        let count = s.samples.count / hop
        guard count > 0 else { return [] }
        var db = [Float](repeating: -80, count: count)
        s.samples.withUnsafeBufferPointer { x in
            for i in 0..<count {
                var sum: Float = 0
                for j in (i * hop)..<((i + 1) * hop) { sum += x[j] * x[j] }
                let rms = (sum / Float(hop)).squareRoot()
                db[i] = max(-80, 20 * log10(max(rms, 1e-6)))
            }
        }
        let half = Int(envelopeRate / 2)
        var prefix = [Double](repeating: 0, count: count + 1)
        for i in 0..<count { prefix[i + 1] = prefix[i] + Double(db[i]) }
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let a = max(0, i - half), b = min(count, i + half + 1)
            out[i] = db[i] - Float((prefix[b] - prefix[a]) / Double(b - a))
        }
        return out
    }

    /// For every lag L from −(other.count − 1) to reference.count − 1: the Pearson correlation of other[i] with
    /// reference[i + L] over their overlap (NaN where it is shorter than `minOverlap` or flat). The products come
    /// from one FFT cross-correlation, the means and spreads from running sums.
    static func pearsonByLag(_ reference: [Float], _ other: [Float], minOverlap: Int) -> [Double] {
        let nr = reference.count, no = other.count
        let fft = RadixTwoFFT(size: nr + no)
        let m = fft.size
        var a = [Float](repeating: 0, count: m), b = a
        for i in 0..<nr { a[i] = reference[i] }
        for i in 0..<no { b[i] = other[i] }
        let bins = m / 2 + 1
        var ar = [Float](repeating: 0, count: bins), ai = ar, br = ar, bi = ar
        a.withUnsafeBufferPointer { x in ar.withUnsafeMutableBufferPointer { r in ai.withUnsafeMutableBufferPointer { i in
            fft.forward(x.baseAddress!, re: r.baseAddress!, im: i.baseAddress!) } } }
        b.withUnsafeBufferPointer { x in br.withUnsafeMutableBufferPointer { r in bi.withUnsafeMutableBufferPointer { i in
            fft.forward(x.baseAddress!, re: r.baseAddress!, im: i.baseAddress!) } } }
        // A · conj(B): the inverse is c[L] = Σ a[i + L] b[i], negative lags wrapped to the end.
        var cr = [Float](repeating: 0, count: bins), ci = cr
        for k in 0..<bins {
            cr[k] = ar[k] * br[k] + ai[k] * bi[k]
            ci[k] = ai[k] * br[k] - ar[k] * bi[k]
        }
        var c = [Float](repeating: 0, count: m)
        cr.withUnsafeMutableBufferPointer { r in ci.withUnsafeMutableBufferPointer { i in c.withUnsafeMutableBufferPointer { o in
            fft.inverse(re: r.baseAddress!, im: i.baseAddress!, output: o.baseAddress!) } } }
        func sums(_ x: [Float]) -> (s: [Double], q: [Double]) {
            var s = [Double](repeating: 0, count: x.count + 1), q = s
            for i in x.indices { s[i + 1] = s[i] + Double(x[i]); q[i + 1] = q[i] + Double(x[i]) * Double(x[i]) }
            return (s, q)
        }
        let (rs, rq) = sums(reference), (os, oq) = sums(other)
        var out = [Double](repeating: .nan, count: nr + no - 1)
        for lag in -(no - 1)...(nr - 1) {
            let from = max(0, -lag), to = min(no, nr - lag)
            let n = to - from
            guard n >= max(2, minOverlap) else { continue }
            let sx = os[to] - os[from], sxx = oq[to] - oq[from]
            let sy = rs[to + lag] - rs[from + lag], syy = rq[to + lag] - rq[from + lag]
            let sxy = Double(c[(lag + m) % m])
            let N = Double(n)
            let vx = sxx - sx * sx / N, vy = syy - sy * sy / N
            guard vx > 1e-9 * N, vy > 1e-9 * N else { continue }
            out[lag + no - 1] = (sxy - sx * sy / N) / (vx * vy).squareRoot()
        }
        return out
    }

    /// The lag (other[i] against reference[i + lag], in samples, between samples) within `radius` of `around`
    /// where the samples match best (|correlation|), over up to three stretches of ≤ 4 s spread over the overlap.
    static func fineLag(_ reference: [Float], _ other: [Float], around: Int, radius: Int, rate: Double) -> Double? {
        let from = max(0, -around + radius), to = min(other.count, reference.count - around - radius)
        guard to - from >= 64 else { return nil }
        let span = to - from
        let chunk = min(Int(4 * rate), max(64, span / 3))
        var starts: [Int] = []
        let pieces = span >= 3 * chunk ? 3 : 1
        for p in 0..<pieces {
            let centre = from + span * (2 * p + 1) / (2 * pieces)
            starts.append(min(max(from, centre - chunk / 2), to - chunk))
        }
        var scores = [Double](repeating: 0, count: 2 * radius + 1)
        reference.withUnsafeBufferPointer { r in
            other.withUnsafeBufferPointer { o in
                for (k, lag) in ((around - radius)...(around + radius)).enumerated() {
                    var sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0, n = 0.0
                    for s in starts {
                        var px: Float = 0, py: Float = 0, pxx: Float = 0, pyy: Float = 0, pxy: Float = 0
                        for i in s..<(s + chunk) {
                            let x = o[i], y = r[i + lag]
                            px += x; py += y; pxx += x * x; pyy += y * y; pxy += x * y
                        }
                        sx += Double(px); sy += Double(py); sxx += Double(pxx); syy += Double(pyy); sxy += Double(pxy)
                        n += Double(chunk)
                    }
                    let vx = sxx - sx * sx / n, vy = syy - sy * sy / n
                    scores[k] = vx > 0 && vy > 0 ? abs((sxy - sx * sy / n) / (vx * vy).squareRoot()) : 0
                }
            }
        }
        guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] > 0 else { return nil }
        var lag = Double(around - radius + best)
        if best > 0, best < scores.count - 1 {
            let a = scores[best - 1], b = scores[best], c = scores[best + 1]
            let d = a - 2 * b + c
            if d < 0 { lag += min(0.5, max(-0.5, 0.5 * (a - c) / d)) }
        }
        return lag
    }
}

extension Project {
    /// Where a clip should start so that its sound lines up with `referenceID`'s, given where its file starts in
    /// the reference's file (`AudioSyncResult.offset`). On frames. `outOfRange` when either clip is a freeze
    /// frame, reversed or ramped, or the two play at different speeds (they can't stay in sync).
    public func syncedStart(of clipID: UUID, to referenceID: UUID, offset: Time) throws -> Time {
        guard let clip = self.clip(clipID), let reference = self.clip(referenceID) else { throw EditError.noSuchClip }
        guard !clip.isRemapped, !reference.isRemapped, clip.speed == reference.speed else { throw EditError.outOfRange }
        // The moment the clip starts on is `clip.sourceStart` in its file: `+ offset` in the reference's.
        return settings.frameRate.snap(reference.timelineTime(atSource: clip.sourceStart + offset))
    }

    /// Moves each clip (with its linked clips) so that its sound lines up with the reference clip's: `offsets`
    /// gives, per clip, where its file starts in the reference's file. A clip that would start before the
    /// timeline's start loses its head instead. Every clip stays on its track; `noRoom` when another clip is in
    /// the way there (nothing changes). Gives the clips moved.
    @discardableResult
    public mutating func syncClips(to referenceID: UUID, offsets: [UUID: Time]) throws -> [UUID] {
        guard let reference = clip(referenceID) else { throw EditError.noSuchClip }
        // The reference's own linked clips stay where they are with it.
        let ids = try groupLeaders(offsets.keys.filter { id in
            id != referenceID && (reference.linkID == nil || clip(id)?.linkID != reference.linkID)
        }.sorted { $0.uuidString < $1.uuidString })
        return try transact { p in
            var moved: [UUID] = []
            for id in ids {
                guard let offset = offsets[id] ?? p.linkedClips(of: id).lazy.compactMap({ offsets[$0.id] }).first else { continue }
                var start = try p.syncedStart(of: id, to: referenceID, offset: offset)
                guard let clip = p.clip(id), let at = p.locate(id) else { continue }
                if start == clip.start { continue }
                if start < .zero {
                    // Its head plays before the timeline starts: trimmed off.
                    let cut = .zero - start
                    guard cut < clip.duration else { throw EditError.noRoom }
                    let trimmed = try p.trimStart(id, to: clip.start + cut)
                    guard trimmed.start == clip.start + cut else { throw EditError.noRoom }
                    start = .zero
                }
                let track = p.tracks[at.track].id
                let placed = try p.move(id, toTrack: track, start: start, mode: .nearestFree)
                guard placed.start == start else { throw EditError.noRoom }
                moved.append(id)
            }
            return moved
        }
    }
}
