import Foundation

// Beat detection for music clips (gaming montages are cut to the music): an onset envelope from the spectral flux
// of the sound, the tempo from its autocorrelation (weighted towards 120 BPM so a beat isn't taken for half or two
// beats), then the beats themselves by dynamic programming (Ellis 2007: each beat is where the sound starts
// something, about one period after the last), and the downbeats from which beat of the bar is accented most in the
// low frequencies (the kick drum). Plain Swift, fed the mono sound the app reads at `AnalysisSignal.standardRate`.
//
// The grid is kept on the media item (`MediaItem.beats`, in the file's own time) and mapped through each clip's
// timing to the timeline (`timelineBeats`), so it follows trims, moves and speed changes.

/// A sound read for analysis: one channel, −1…1.
public struct AnalysisSignal: Hashable, Sendable {
    /// What the app reads sound at for analysis (beats, sync, silence): plenty for rhythm and lining up, and a
    /// quarter of the data of 44.1 kHz.
    public static let standardRate = 11_025.0

    public var sampleRate: Double
    public var samples: [Float]

    public init(sampleRate: Double, samples: [Float]) {
        self.sampleRate = sampleRate
        self.samples = samples
    }

    public var duration: Time { sampleRate > 0 ? Time(seconds: Double(samples.count) / sampleRate) : .zero }
    public var isEmpty: Bool { samples.isEmpty || sampleRate <= 0 }

    /// Several channels interleaved (L R L R…) made into one, their average.
    public static func downmix(_ interleaved: [Float], channels: Int, sampleRate: Double) -> AnalysisSignal {
        let c = max(1, channels)
        guard c > 1 else { return AnalysisSignal(sampleRate: sampleRate, samples: interleaved) }
        var out = [Float](repeating: 0, count: interleaved.count / c)
        for i in out.indices {
            var sum: Float = 0
            for k in 0..<c { sum += interleaved[i * c + k] }
            out[i] = sum / Float(c)
        }
        return AnalysisSignal(sampleRate: sampleRate, samples: out)
    }
}

/// What beat detection looks for.
public struct BeatSettings: Hashable, Codable, Sendable {
    /// The tempo range searched, in beats per minute.
    public var minBPM: Double = 60
    public var maxBPM: Double = 200
    /// The tempo the search leans towards when the music could be heard at two speeds.
    public var preferredBPM: Double = 120
    /// Beats in a bar, for the downbeats (4 for most music, 3 for a waltz).
    public var beatsPerBar: Int = 4
    /// How strictly beats keep to one period (higher: steadier; music with tempo changes wants lower).
    public var tightness: Double = 100

    public init(minBPM: Double = 60, maxBPM: Double = 200, preferredBPM: Double = 120, beatsPerBar: Int = 4,
                tightness: Double = 100) {
        self.minBPM = minBPM; self.maxBPM = maxBPM; self.preferredBPM = preferredBPM
        self.beatsPerBar = beatsPerBar; self.tightness = tightness
    }

    /// Values made usable: a range of at least an octave inside 30…300 BPM, 1…16 beats a bar.
    public var clamped: BeatSettings {
        var s = self
        s.minBPM = (minBPM.isFinite ? minBPM : 60).clamped(30, 240)
        s.maxBPM = (maxBPM.isFinite ? maxBPM : 200).clamped(s.minBPM * 2, 300)
        s.preferredBPM = (preferredBPM.isFinite ? preferredBPM : 120).clamped(s.minBPM, s.maxBPM)
        s.beatsPerBar = min(max(beatsPerBar, 1), 16)
        s.tightness = (tightness.isFinite ? tightness : 100).clamped(1, 1000)
        return s
    }
}

/// The beats found in a media file, in its own time. Saved with the media item (`MediaItem.beats`).
public struct BeatGrid: Hashable, Codable, Sendable {
    /// The tempo, beats per minute.
    public var bpm: Double
    /// Every beat, in the file's time, in order.
    public var beats: [Time]
    public var beatsPerBar: Int
    /// The index in `beats` of the first downbeat (the "one" of a bar), 0 ..< beatsPerBar.
    public var firstDownbeat: Int
    /// How sure the detection is of the tempo, 0…1 (low for speech, noise or free-time music).
    public var confidence: Double

    public init(bpm: Double, beats: [Time], beatsPerBar: Int = 4, firstDownbeat: Int = 0, confidence: Double = 1) {
        self.bpm = bpm; self.beats = beats; self.beatsPerBar = max(1, beatsPerBar)
        self.firstDownbeat = firstDownbeat; self.confidence = confidence
    }

    /// Whether beat `index` is the first of a bar.
    public func isDownbeat(_ index: Int) -> Bool {
        let n = max(1, beatsPerBar)
        return ((index - firstDownbeat) % n + n) % n == 0
    }

    public var downbeats: [Time] { beats.indices.filter(isDownbeat).map { beats[$0] } }

    /// A grid fit to keep: finite values, beats in order, inside `0…length` (when given), no two at the same time.
    public func cleaned(length: Time?) -> BeatGrid {
        var g = self
        g.bpm = bpm.isFinite ? bpm.clamped(1, 1000) : 120
        g.beatsPerBar = min(max(beatsPerBar, 1), 16)
        g.confidence = confidence.isFinite ? confidence.clamped(0, 1) : 0
        var seen = Set<Time>()
        g.beats = beats.filter { t in t >= .zero && (length.map { t <= $0 } ?? true) }.sorted().filter { seen.insert($0).inserted }
        g.firstDownbeat = ((firstDownbeat % g.beatsPerBar) + g.beatsPerBar) % g.beatsPerBar
        return g
    }
}

/// How strongly the sound starts something, `rate` values a second (one every ~10 ms).
public struct OnsetEnvelope: Hashable, Sendable {
    public var rate: Double
    /// Over all frequencies: normalised (zero mean of the local average, unit spread), never negative.
    public var strength: [Float]
    /// The same in the lows only (under ~150 Hz: the kick), for downbeats.
    public var low: [Float]

    public func time(ofFrame f: Double) -> Time { Time(seconds: f / rate) }
}

public enum BeatDetector {
    /// The whole analysis. nil when the sound is too short (under ~2 s) or silent.
    public static func analyze(_ signal: AnalysisSignal, settings: BeatSettings = BeatSettings()) -> BeatGrid? {
        let s = settings.clamped
        let env = onsetEnvelope(signal)
        guard env.strength.count > Int(2 * env.rate), env.strength.contains(where: { $0 > 0 }) else { return nil }
        guard let tempo = tempo(env, settings: s) else { return nil }
        let period = env.rate * 60 / tempo.bpm
        let frames = track(env, period: period, tightness: s.tightness)
        guard frames.count >= 2 else { return nil }
        let refined = frames.map { refine(env.strength, at: $0) }
        let beats = refined.map { env.time(ofFrame: $0) }
        // The tempo the beats actually keep (the median gap), finer than the autocorrelation's lag.
        let gaps = zip(refined, refined.dropFirst()).map { $1 - $0 }.sorted()
        let bpm = gaps.isEmpty ? tempo.bpm : env.rate * 60 / gaps[gaps.count / 2]
        let first = downbeatPhase(env, beats: frames, beatsPerBar: s.beatsPerBar)
        return BeatGrid(bpm: bpm, beats: beats, beatsPerBar: s.beatsPerBar, firstDownbeat: first,
                        confidence: tempo.confidence)
    }

    // MARK: Onsets

    /// Spectral flux: frames of ~46 ms every ~10 ms (Hann), log-compressed magnitudes, the rises summed over the
    /// frequencies. Then the slow drift taken out (minus the average over ±0.25 s, negatives dropped) and scaled
    /// to unit spread, so loudness doesn't matter.
    public static func onsetEnvelope(_ signal: AnalysisSignal) -> OnsetEnvelope {
        let sr = signal.sampleRate
        guard sr > 0, !signal.samples.isEmpty else { return OnsetEnvelope(rate: 100, strength: [], low: []) }
        let hop = max(1, Int((sr * 0.01).rounded()))
        var n = 64
        while Double(n) < sr * 0.046 { n <<= 1 }
        let fft = RadixTwoFFT(size: n)
        n = fft.size
        let window = (0..<n).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n))) }
        let bins = n / 2 + 1
        let lowBins = max(2, min(bins, Int((150 * Double(n) / sr).rounded(.up)) + 1))
        let count = signal.samples.count / hop + 1
        var strength = [Float](repeating: 0, count: count), low = strength
        var frame = [Float](repeating: 0, count: n)
        var re = [Float](repeating: 0, count: bins), im = re
        var previous = [Float](repeating: 0, count: bins), current = previous
        let gain = Float(100) / Float(n / 2)
        signal.samples.withUnsafeBufferPointer { x in
            for f in 0..<count {
                let centre = f * hop
                for i in 0..<n {
                    let j = centre - n / 2 + i
                    frame[i] = j >= 0 && j < x.count ? x[j] * window[i] : 0
                }
                frame.withUnsafeBufferPointer { input in
                    re.withUnsafeMutableBufferPointer { r in
                        im.withUnsafeMutableBufferPointer { m in fft.forward(input.baseAddress!, re: r.baseAddress!, im: m.baseAddress!) }
                    }
                }
                var all: Float = 0, lows: Float = 0
                for k in 0..<bins {
                    let mag = (re[k] * re[k] + im[k] * im[k]).squareRoot()
                    let v = log1p(gain * mag)
                    current[k] = v
                    let rise = max(0, v - previous[k])
                    if f > 0 {
                        all += rise
                        if k < lowBins { lows += rise }
                    }
                }
                swap(&previous, &current)
                strength[f] = all
                low[f] = lows
            }
        }
        let rate = sr / Double(hop)
        return OnsetEnvelope(rate: rate, strength: normalized(strength, rate: rate), low: normalized(low, rate: rate))
    }

    /// Minus the local average (±0.25 s), negatives dropped, divided by the spread. All zero when flat.
    static func normalized(_ x: [Float], rate: Double) -> [Float] {
        guard !x.isEmpty else { return [] }
        let half = max(1, Int(rate * 0.25))
        var prefix = [Double](repeating: 0, count: x.count + 1)
        for i in x.indices { prefix[i + 1] = prefix[i] + Double(x[i]) }
        var out = [Float](repeating: 0, count: x.count)
        for i in x.indices {
            let a = max(0, i - half), b = min(x.count, i + half + 1)
            let mean = (prefix[b] - prefix[a]) / Double(b - a)
            out[i] = Float(max(0, Double(x[i]) - mean))
        }
        let meanSquare = out.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(out.count)
        guard meanSquare > 1e-12 else { return [Float](repeating: 0, count: x.count) }
        let scale = Float(1 / meanSquare.squareRoot())
        return out.map { $0 * scale }
    }

    // MARK: Tempo

    /// The tempo from the onsets' autocorrelation over the searched range, weighted by a log-normal around the
    /// preferred tempo (one octave wide). `confidence`: how much the best lag stands out (its autocorrelation over
    /// the onsets' own energy), 0…1.
    public static func tempo(_ env: OnsetEnvelope, settings: BeatSettings = BeatSettings()) -> (bpm: Double, confidence: Double)? {
        let s = settings.clamped
        let x = env.strength
        let lo = max(1, Int((env.rate * 60 / s.maxBPM).rounded(.down)))
        let hi = min(x.count - 1, Int((env.rate * 60 / s.minBPM).rounded(.up)))
        guard hi > lo + 1 else { return nil }
        let energy = x.reduce(0.0) { $0 + Double($1) * Double($1) }
        guard energy > 0 else { return nil }
        var ac = [Double](repeating: 0, count: hi + 2)
        x.withUnsafeBufferPointer { p in
            for lag in max(0, lo - 1)...min(x.count - 1, hi + 1) {
                var sum = 0.0
                for i in 0..<(p.count - lag) { sum += Double(p[i]) * Double(p[i + lag]) }
                // Fewer products at long lags: scaled up so long lags aren't favoured less for it.
                ac[lag] = sum * Double(p.count) / Double(p.count - lag)
            }
        }
        func weight(_ lag: Double) -> Double {
            let bpm = env.rate * 60 / lag
            let octaves = log2(bpm / s.preferredBPM)
            return exp(-0.5 * octaves * octaves)
        }
        var best = lo
        for lag in lo...hi where ac[lag] * weight(Double(lag)) > ac[best] * weight(Double(best)) { best = lag }
        // Between lags: a parabola through the peak and its neighbours.
        var lag = Double(best)
        if best > lo, best < hi {
            let a = ac[best - 1], b = ac[best], c = ac[best + 1]
            let d = a - 2 * b + c
            if d < 0 { lag += min(0.5, max(-0.5, 0.5 * (a - c) / d)) }
        }
        let confidence = min(1, max(0, ac[best] / energy))
        return (env.rate * 60 / lag, confidence)
    }

    // MARK: Beats

    /// The beat frames: dynamic programming over the onsets (smoothed), each beat about `period` after the one
    /// before, a jump of a different length costing `tightness × log(ratio)²`. Weak beats at the very start and
    /// end (before the music, after it) are dropped.
    public static func track(_ env: OnsetEnvelope, period: Double, tightness: Double = 100) -> [Int] {
        let n = env.strength.count
        guard n > 0, period >= 1 else { return [] }
        // Smoothed with a Gaussian of a 32nd of the period, as in Ellis.
        let sigma = max(0.5, period / 32)
        let radius = Int((3 * sigma).rounded(.up))
        let kernel = (-radius...radius).map { exp(-0.5 * Double($0 * $0) / (sigma * sigma)) }
        var local = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var sum = 0.0
            for (k, w) in kernel.enumerated() {
                let j = i + k - radius
                if j >= 0, j < n { sum += w * Double(env.strength[j]) }
            }
            local[i] = sum
        }
        var score = local
        var back = [Int](repeating: -1, count: n)
        let near = max(1, Int((period / 2).rounded())), far = max(near + 1, Int((2 * period).rounded()))
        for t in 0..<n {
            var bestValue = -Double.infinity, bestFrom = -1
            let from = max(0, t - far), to = t - near
            if to >= from {
                for prev in from...to {
                    let r = log(Double(t - prev) / period)
                    let v = score[prev] - tightness * r * r
                    if v > bestValue { bestValue = v; bestFrom = prev }
                }
            }
            if bestFrom >= 0, bestValue > 0 { score[t] = local[t] + bestValue; back[t] = bestFrom }
        }
        // The last beat: the best score within the last period.
        let tail = max(0, n - Int(period.rounded(.up)))
        guard var t = (tail..<n).max(by: { score[$0] < score[$1] }) else { return [] }
        var beats: [Int] = []
        while t >= 0 { beats.append(t); t = back[t] }
        beats.reverse()
        // Trim beats in silence at the ends: below half the beats' root-mean-square onset.
        let rms = (beats.reduce(0.0) { $0 + local[$1] * local[$1] } / Double(max(1, beats.count))).squareRoot()
        let floor = 0.5 * rms
        while let f = beats.first, local[f] < floor { beats.removeFirst() }
        while let l = beats.last, local[l] < floor { beats.removeLast() }
        return beats
    }

    /// A beat frame moved onto the strongest onset within a frame of it, between frames (parabola).
    static func refine(_ x: [Float], at f: Int) -> Double {
        var peak = f
        for j in max(0, f - 1)...min(x.count - 1, f + 1) where x[j] > x[peak] { peak = j }
        guard peak > 0, peak + 1 < x.count else { return Double(peak) }
        let a = Double(x[peak - 1]), b = Double(x[peak]), c = Double(x[peak + 1])
        let d = a - 2 * b + c
        guard d < 0 else { return Double(peak) }
        return Double(peak) + min(0.5, max(-0.5, 0.5 * (a - c) / d))
    }

    /// Which of the first `beatsPerBar` beats starts the bars: the phase whose beats have the strongest low onsets
    /// (with a little of the full-range onsets, for music without a kick).
    public static func downbeatPhase(_ env: OnsetEnvelope, beats: [Int], beatsPerBar: Int) -> Int {
        let n = max(1, beatsPerBar)
        guard n > 1, beats.count >= n else { return 0 }
        func accent(_ f: Int) -> Double {
            var best = 0.0
            for j in max(0, f - 2)...min(env.low.count - 1, f + 2) {
                best = max(best, Double(env.low[j]) + 0.25 * Double(env.strength[j]))
            }
            return best
        }
        var sums = [Double](repeating: 0, count: n), counts = [Int](repeating: 0, count: n)
        for (i, f) in beats.enumerated() { sums[i % n] += accent(f); counts[i % n] += 1 }
        let means = (0..<n).map { counts[$0] > 0 ? sums[$0] / Double(counts[$0]) : 0 }
        return means.indices.max { means[$0] < means[$1] } ?? 0
    }
}

extension Double {
    fileprivate func clamped(_ low: Double, _ high: Double) -> Double { Swift.min(Swift.max(self, low), high) }
}

// MARK: - Beats on the timeline

/// A beat where it is heard on the timeline.
public struct TimelineBeat: Hashable, Sendable {
    public var time: Time
    public var isDownbeat: Bool
    /// The clip it comes from, and its index in that clip's media's `BeatGrid.beats`.
    public var clipID: UUID
    public var index: Int
}

extension Project {
    /// Keeps (nil: removes) the beats found in a media file. Cleaned (ordered, inside the file). `noSuchMedia` for a
    /// file that isn't a video or sound.
    public mutating func setBeatGrid(_ grid: BeatGrid?, for mediaID: UUID) throws {
        guard let i = media.firstIndex(where: { $0.id == mediaID }),
              media[i].kind == .video || media[i].kind == .audio else { throw EditError.noSuchMedia }
        media[i].beats = grid?.cleaned(length: media[i].duration)
    }

    /// The beats heard on the timeline: every clip of a media file with a beat grid, through its timing (speed,
    /// ramps, reverse; none from a freeze frame), on the clip. Linked picture and sound give each beat once. Only
    /// `clipIDs` when given; none of `excluding`'s (and their linked clips'). In time order.
    public func timelineBeats(clipIDs: Set<UUID>? = nil, excluding: Set<UUID> = []) -> [TimelineBeat] {
        var excludedLinks = Set<UUID>()
        for id in excluding { if let l = clip(id)?.linkID { excludedLinks.insert(l) } }
        var out: [TimelineBeat] = []
        var seen = Set<Time>()
        for track in tracks {
            for clip in track.clips where !clip.freeze {
                if let only = clipIDs, !only.contains(clip.id) { continue }
                if excluding.contains(clip.id) || clip.linkID.map(excludedLinks.contains) == true { continue }
                guard let grid = mediaItem(clip.mediaID)?.beats, !grid.beats.isEmpty else { continue }
                let piece = clip.sourceRange
                // Binary search for the first beat in the piece.
                var lowIndex = 0, high = grid.beats.count
                while lowIndex < high {
                    let mid = (lowIndex + high) / 2
                    if grid.beats[mid] < piece.start { lowIndex = mid + 1 } else { high = mid }
                }
                var i = lowIndex
                while i < grid.beats.count, grid.beats[i] < piece.end {
                    let t = clip.timelineTime(atSource: grid.beats[i])
                    if t >= clip.start, t < clip.end, seen.insert(t).inserted {
                        out.append(TimelineBeat(time: t, isDownbeat: grid.isDownbeat(i), clipID: clip.id, index: i))
                    }
                    i += 1
                }
            }
        }
        return out.sorted { $0.time < $1.time }
    }

    /// The beats as snap points (on frames): for `snapPoints(…, beats: true)` and the timeline's own snapping.
    /// The dragged clip's own beats (and its linked clips') aren't included: they move with it.
    public func beatSnapPoints(ignoring clipID: UUID? = nil) -> [Time] {
        let rate = settings.frameRate
        return Array(Set(timelineBeats(excluding: clipID.map { [$0] } ?? []).map { rate.snap($0.time) })).sorted()
    }

    /// Puts a marker on the beats of a clip (every `every`th, counted from its first beat; only the bars' first
    /// beats with `downbeatsOnly`), named "Beat n" or "Bar n", skipping frames that already have a marker. Gives how
    /// many were added. `noSuchClip`; `outOfRange` when the clip has no beats.
    @discardableResult
    public mutating func addBeatMarkers(clipID: UUID, every: Int = 1, downbeatsOnly: Bool = false,
                                        color: MarkerColor = .purple) throws -> Int {
        guard clip(clipID) != nil else { throw EditError.noSuchClip }
        let beats = timelineBeats(clipIDs: [clipID]).filter { !downbeatsOnly || $0.isDownbeat }
        guard !beats.isEmpty else { throw EditError.outOfRange }
        let step = max(1, every)
        let rate = settings.frameRate
        var taken = Set(markers.map { rate.snap($0.time) })
        var added = 0
        for (n, beat) in beats.enumerated() where n % step == 0 {
            let t = rate.snap(beat.time)
            guard taken.insert(t).inserted else { continue }
            addMarker(at: t, name: downbeatsOnly ? "Bar \(n + 1)" : "Beat \(n + 1)", color: color)
            added += 1
        }
        return added
    }

    /// Cut to the beat: each of the clips (one per link group, in timeline order) is trimmed at its end, rippling
    /// what follows on its tracks, so it lasts `every` beats from the first beat at or after its start; clips that
    /// touch then all start and end on beats. A clip whose media runs out first ends on the last beat it reaches;
    /// one that doesn't reach a single beat, or starts after the last, is left alone. Beats come from `beatSource`
    /// (a clip) or every clip with beats but those being cut, worked out again after each trim. Gives the clips
    /// trimmed. `outOfRange` when no beats are heard; `trackLocked` and the like as `trimEnd(ripple:)`.
    @discardableResult
    public mutating func cutToBeats(_ clipIDs: [UUID], every: Int = 1, beatSource: UUID? = nil) throws -> [UUID] {
        let step = max(1, every)
        let targets = try groupLeaders(clipIDs)
        let excluded = Set(targets.flatMap { linkedClips(of: $0).map(\.id) + [$0] })
        func beats(_ p: Project) -> [Time] {
            p.timelineBeats(clipIDs: beatSource.map { [$0] }, excluding: beatSource == nil ? excluded : []).map(\.time)
        }
        guard !beats(self).isEmpty else { throw EditError.outOfRange }
        let half = Time(flicks: frame.flicks / 2)
        return try transact { p in
            var trimmed: [UUID] = []
            let ordered = targets.compactMap { p.clip($0) }.sorted { ($0.start, $0.id.uuidString) < ($1.start, $1.id.uuidString) }.map(\.id)
            for id in ordered {
                guard let clip = p.clip(id) else { continue }
                let grid = beats(p)
                guard let first = grid.firstIndex(where: { $0 >= clip.start - half }) else { continue }
                // How far the media lets it go.
                let group = try p.unlockedGroup(id)
                var reach = Time(flicks: Int64.max / 4)
                for at in group {
                    let c = p.tracks[at.track].clips[at.clip]
                    if let length = p.sourceLength(of: c) {
                        reach = min(reach, c.start + Time(flicks: p.framesAvailable(c, mediaLength: length) * p.frame.flicks))
                    }
                }
                var k = min(step, grid.count - 1 - first)
                while k > 0, p.settings.frameRate.snap(grid[first + k]) > reach { k -= 1 }
                guard k > 0 else { continue }
                let end = p.settings.frameRate.snap(grid[first + k])
                guard end > clip.start, end != clip.end else { if end == clip.end { trimmed.append(id) }; continue }
                try p.trimEnd(id, to: end, ripple: true)
                trimmed.append(id)
            }
            return trimmed
        }
    }

    /// Cuts each of the clips (and its linked clips) on every `every`th beat inside it, counted from its first
    /// beat, so a long clip becomes pieces that change on the beat. Gives the new pieces (their first clips).
    /// `outOfRange` when no beat falls inside any of them.
    @discardableResult
    public mutating func splitAtBeats(_ clipIDs: [UUID], every: Int = 1, beatSource: UUID? = nil) throws -> [UUID] {
        let step = max(1, every)
        let targets = try groupLeaders(clipIDs)
        let excluded = Set(targets.flatMap { linkedClips(of: $0).map(\.id) + [$0] })
        let grid = timelineBeats(clipIDs: beatSource.map { [$0] }, excluding: beatSource == nil ? excluded : [])
            .map { settings.frameRate.snap($0.time) }
        let half = Time(flicks: frame.flicks / 2)
        return try transact { p in
            var pieces: [UUID] = []
            for id in targets {
                guard let clip = p.clip(id) else { continue }
                guard let first = grid.firstIndex(where: { $0 >= clip.start - half }) else { continue }
                var cuts: [Time] = []
                var i = first
                while i < grid.count, grid[i] < clip.end {
                    if grid[i] > clip.start, cuts.last != grid[i] { cuts.append(grid[i]) }
                    i += step
                }
                for cut in cuts.reversed() { pieces.append(try p.split(id, at: cut).right) }
            }
            guard !pieces.isEmpty else { throw EditError.outOfRange }
            return pieces
        }
    }

    /// One clip of each link group among `ids` (the first named), all of them existing.
    func groupLeaders(_ ids: [UUID]) throws -> [UUID] {
        var out: [UUID] = [], links = Set<UUID>(), seen = Set<UUID>()
        for id in ids {
            guard let c = clip(id) else { throw EditError.noSuchClip }
            guard seen.insert(id).inserted else { continue }
            if let l = c.linkID { guard links.insert(l).inserted else { continue } }
            out.append(id)
        }
        return out
    }

    /// The times a dragged clip or edge can snap to, with the beats heard on the timeline when `beats` (see
    /// `beatSnapPoints`).
    public func snapPoints(ignoring clipID: UUID? = nil, extra: [Time] = [], beats: Bool) -> [Time] {
        let points = snapPoints(ignoring: clipID, extra: extra)
        guard beats else { return points }
        return Array(Set(points).union(beatSnapPoints(ignoring: clipID))).sorted()
    }
}
