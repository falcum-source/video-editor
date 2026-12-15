import Foundation

// Remix (as Premiere's Remix tool): a music clip made a chosen length by cutting the song and joining it again at
// places where it sounds the same, so it still starts at its own start and ends at its own ending, only where the
// video ends. Longer than the song works the same way: sections are played again ("extend").
//
// How:
// 1. Each beat of the song (BeatDetection.swift) gets a profile: a chroma (how much of each of the 12 pitch
//    classes, from an FFT of the analysis sound), the spread over 8 frequency bands (the timbre) and its loudness.
// 2. Every pair of beats is compared (a self-similarity matrix); a jump from beat boundary p to boundary q sounds
//    seamless when the bar before p is like the bar before q and the bar after p like the bar after q.
// 3. A dynamic programme over (beats played, where in the song) finds the cheapest way from the song's start to
//    its true ending that plays the target length: every jump costs something, more when it isn't on a downbeat,
//    much more when it breaks the bar (only taken to land within a beat of the target), and more the less alike
//    the two places sound. The first and last bars (`keepIntroBars`, `keepOutroBars`) are never jumped over.
//
// Plain Swift and deterministic: the same sound, grid and target give the same remix. The app reads the sound
// (`AnalysisSignal`, 11 025 Hz mono) and applies the plan with `Project.applyMusicRemix` (one undo step).

/// How the pieces of a remix are joined.
public enum MusicRemixCrossfade: String, Codable, CaseIterable, Sendable {
    /// Hard cuts.
    case none
    /// A crossfade of about 50 ms (at least a frame): the join is heard as part of the song.
    case short
    /// A crossfade of one beat: softer, for music whose sections don't match closely.
    case beat
}

/// What a remix looks for.
public struct MusicRemixSettings: Hashable, Codable, Sendable {
    /// How far from the target the remix may end, in beats.
    public var toleranceBeats: Double = 1
    /// What one jump costs (higher: fewer jumps, a less exact length is never accepted for it though).
    public var jumpCost: Double = 1
    /// Bars at the start and the end of the song that are always played as they are.
    public var keepIntroBars: Int = 2
    public var keepOutroBars: Int = 2
    /// Silence before and after the music is left out of the song's start and end.
    public var trimSilence: Bool = true
    public var crossfade: MusicRemixCrossfade = .short

    public init(toleranceBeats: Double = 1, jumpCost: Double = 1, keepIntroBars: Int = 2, keepOutroBars: Int = 2,
                trimSilence: Bool = true, crossfade: MusicRemixCrossfade = .short) {
        self.toleranceBeats = toleranceBeats; self.jumpCost = jumpCost
        self.keepIntroBars = keepIntroBars; self.keepOutroBars = keepOutroBars
        self.trimSilence = trimSilence; self.crossfade = crossfade
    }

    var clamped: MusicRemixSettings {
        var s = self
        s.toleranceBeats = toleranceBeats.isFinite ? min(max(toleranceBeats, 0.25), 8) : 1
        s.jumpCost = jumpCost.isFinite ? min(max(jumpCost, 0), 20) : 1
        s.keepIntroBars = min(max(keepIntroBars, 0), 16)
        s.keepOutroBars = min(max(keepOutroBars, 0), 16)
        return s
    }
}

/// One piece of the song, in the media file's time.
public struct MusicRemixSegment: Hashable, Codable, Sendable {
    public var sourceStart: Time
    public var sourceEnd: Time
    public init(sourceStart: Time, sourceEnd: Time) { self.sourceStart = sourceStart; self.sourceEnd = sourceEnd }
    public var duration: Time { sourceEnd - sourceStart }
}

/// One join of a remix: the song is left at `from` and picked up at `to` (media time).
public struct MusicRemixJump: Hashable, Codable, Sendable {
    public var from: Time
    public var to: Time
    /// How alike the two places sound, 0…1 (1: the same).
    public var similarity: Double
    /// Both on the first beat of a bar.
    public var onDownbeat: Bool
    /// The bar goes on unbroken (both at the same beat of the bar).
    public var keepsBar: Bool
}

/// A remix worked out: play `segments` one after the other.
public struct MusicRemixPlan: Hashable, Codable, Sendable {
    public var mediaID: UUID?
    public var segments: [MusicRemixSegment]
    public var jumps: [MusicRemixJump]
    /// What was asked for and what the segments add up to.
    public var target: Time
    public var duration: Time
    /// One beat (the median), the unit of the tolerance.
    public var beat: Time
    /// The length is within the tolerance of the target.
    public var withinTolerance: Bool
    /// The song as it is, start to end (silence left out): the remix's longest stretch without jumps is this.
    public var songRange: TimeRange

    /// How far the remix ends from the target (positive: later).
    public var error: Time { duration - target }
    /// The song is longer than the target (cut) or shorter (extended).
    public var extends: Bool { duration > songRange.duration }
}

public enum MusicRemixError: Error, Equatable {
    /// No steady beat in the sound (speech, noise, free-time music).
    case noBeat
    /// The song is too short to cut (fewer than a few bars). A target shorter than the intro and outro together
    /// gives the shortest remix there is (`withinTolerance` false), not this.
    case tooShort
    /// The target is more than the remix can plan in one go (over 20× the song or about an hour).
    case tooLong
    case cancelled
    /// The clip isn't a sound clip on an audio track, or plays at another speed, backwards or frozen.
    case notMusic
    /// The clip is the sound of a video (linked to its picture): unlink it first.
    case linkedToPicture
    /// Other clips on the track are where the remix would go.
    case noRoom
    /// The target ends at or before the remix would start (or there are no marks / no video).
    case noTarget
}

/// What each beat sounds like.
public struct MusicBeatFeatures: Hashable, Sendable {
    /// The beats used (inside the song), in media time.
    public var beats: [Time]
    /// For each beat: whether it starts a bar, and which beat of the bar it is (0: the downbeat).
    public var phase: [Int]
    public var beatsPerBar: Int
    /// Per unit (the stretch from beat k to beat k + 1): normalised chroma (12), normalised timbre (8), loudness (dB).
    public var chroma: [[Float]]
    public var timbre: [[Float]]
    public var loudness: [Float]
    /// Where the music starts and ends (silence left out when asked).
    public var songStart: Time
    public var songEnd: Time

    public var units: Int { max(0, beats.count - 1) }
}

public enum MusicRemixer {
    // MARK: Features

    /// The song's start and end: where the sound first and last reaches 45 dB under its loudest (50 ms windows),
    /// a little release kept at the end. The whole file when `trim` is off or it's silent.
    public static func songRange(_ signal: AnalysisSignal, trim: Bool = true) -> TimeRange {
        let whole = TimeRange(start: .zero, duration: signal.duration)
        guard trim, !signal.isEmpty else { return whole }
        let window = max(1, Int(signal.sampleRate * 0.05))
        let count = signal.samples.count / window
        guard count > 2 else { return whole }
        var levels = [Float](repeating: 0, count: count)
        signal.samples.withUnsafeBufferPointer { x in
            for w in 0..<count {
                var sum: Float = 0
                for i in (w * window)..<((w + 1) * window) { sum += x[i] * x[i] }
                levels[w] = (sum / Float(window)).squareRoot()
            }
        }
        guard let peak = levels.max(), peak > 1e-5 else { return whole }
        let floor = peak * powf(10, -45 / 20)
        guard let first = levels.firstIndex(where: { $0 >= floor }), let last = levels.lastIndex(where: { $0 >= floor })
        else { return whole }
        let start = Time(seconds: Double(first * window) / signal.sampleRate)
        let end = min(signal.duration, Time(seconds: (Double((last + 1) * window) / signal.sampleRate) + 0.25))
        return TimeRange(start: start, duration: end - start)
    }

    /// The profile of every beat of the song: an FFT of the analysis sound (2048 points, hop 1024), each frame's
    /// magnitudes summed into pitch classes (65 Hz…2.1 kHz) and 8 log-spaced bands (50 Hz…5 kHz), averaged over
    /// the frames inside each beat; the loudness from the samples themselves.
    public static func features(_ signal: AnalysisSignal, grid: BeatGrid, trimSilence: Bool = true) -> MusicBeatFeatures {
        let range = songRange(signal, trim: trimSilence)
        let n = max(1, grid.beatsPerBar)
        // Beats inside the song, with their place in the bar from the grid's own numbering.
        var beats: [Time] = [], phase: [Int] = []
        for (i, b) in grid.beats.enumerated() where b >= range.start && b <= range.end {
            if let last = beats.last, b <= last { continue }
            beats.append(b)
            phase.append(((i - grid.firstDownbeat) % n + n) % n)
        }
        let units = max(0, beats.count - 1)
        var chroma = [[Float]](repeating: [Float](repeating: 0, count: 12), count: units)
        var timbre = [[Float]](repeating: [Float](repeating: 0, count: 8), count: units)
        var loudness = [Float](repeating: -100, count: units)
        let sr = signal.sampleRate
        guard units > 0, sr > 0, !signal.samples.isEmpty else {
            return MusicBeatFeatures(beats: beats, phase: phase, beatsPerBar: n, chroma: chroma, timbre: timbre,
                                     loudness: loudness, songStart: range.start, songEnd: range.end)
        }
        func sample(_ t: Time) -> Int { min(signal.samples.count, max(0, Int((t.seconds * sr).rounded()))) }

        // Loudness per unit.
        signal.samples.withUnsafeBufferPointer { x in
            for k in 0..<units {
                let a = sample(beats[k]), b = sample(beats[k + 1])
                guard b > a else { continue }
                var sum: Double = 0
                for i in a..<b { sum += Double(x[i]) * Double(x[i]) }
                loudness[k] = Float(10 * log10(max(1e-10, sum / Double(b - a))))
            }
        }

        // Spectra, frame by frame, added to the unit each frame's centre falls in.
        let fft = RadixTwoFFT(size: 2048)
        let size = fft.size, hop = size / 2, bins = size / 2 + 1
        let window = (0..<size).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(size))) }
        var pitchClass = [Int](repeating: -1, count: bins), band = [Int](repeating: -1, count: bins)
        for k in 1..<bins {
            let f = Double(k) * sr / Double(size)
            if f >= 65, f <= 2100 {
                let midi = 12 * log2(f / 440) + 69
                pitchClass[k] = ((Int(midi.rounded()) % 12) + 12) % 12
            }
            if f >= 50, f <= 5000 { band[k] = min(7, Int(8 * log(f / 50) / log(100))) }
        }
        var frames = [Int](repeating: 0, count: units)
        var frame = [Float](repeating: 0, count: size)
        var re = [Float](repeating: 0, count: bins), im = re
        let first = sample(beats[0]), last = sample(beats[units])
        var unit = 0
        signal.samples.withUnsafeBufferPointer { x in
            var centre = first + hop / 2
            while centre < last {
                while unit < units - 1, centre >= sample(beats[unit + 1]) { unit += 1 }
                for i in 0..<size {
                    let j = centre - size / 2 + i
                    frame[i] = j >= 0 && j < x.count ? x[j] * window[i] : 0
                }
                frame.withUnsafeBufferPointer { input in
                    re.withUnsafeMutableBufferPointer { r in
                        im.withUnsafeMutableBufferPointer { m in fft.forward(input.baseAddress!, re: r.baseAddress!, im: m.baseAddress!) }
                    }
                }
                for k in 1..<bins {
                    let mag = (re[k] * re[k] + im[k] * im[k]).squareRoot()
                    if pitchClass[k] >= 0 { chroma[unit][pitchClass[k]] += mag }
                    if band[k] >= 0 { timbre[unit][band[k]] += mag * mag }
                }
                frames[unit] += 1
                centre += hop
            }
        }
        // A unit shorter than a hop got no frame: it borrows its neighbour's.
        for k in 0..<units where frames[k] == 0 {
            if let near = (k..<units).first(where: { frames[$0] > 0 }) ?? (0..<k).last(where: { frames[$0] > 0 }) {
                chroma[k] = chroma[near]; timbre[k] = timbre[near]
            }
        }
        for k in 0..<units {
            timbre[k] = timbre[k].map { log1p($0 / Float(max(1, frames[k])) * 1e-2) }
            chroma[k] = unitVector(chroma[k])
            timbre[k] = unitVector(timbre[k])
        }
        return MusicBeatFeatures(beats: beats, phase: phase, beatsPerBar: n, chroma: chroma, timbre: timbre,
                                 loudness: loudness, songStart: range.start, songEnd: range.end)
    }

    static func unitVector(_ v: [Float]) -> [Float] {
        let norm = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return norm > 1e-9 ? v.map { $0 / norm } : v
    }

    /// How alike two units sound, 0…1: chroma mostly, then timbre and loudness.
    static func similarity(_ f: MusicBeatFeatures, _ a: Int, _ b: Int) -> Float {
        var c: Float = 0, t: Float = 0
        for i in 0..<12 { c += f.chroma[a][i] * f.chroma[b][i] }
        for i in 0..<8 { t += f.timbre[a][i] * f.timbre[b][i] }
        let l = max(0, 1 - abs(f.loudness[a] - f.loudness[b]) / 12)
        return 0.55 * c + 0.3 * t + 0.15 * l
    }

    // MARK: Planning

    /// A remix of the song `target` long: reads the beats from `grid` (found with `BeatDetector` when nil).
    /// `progress` gets 0…1; `isCancelled` is asked between steps (throws `cancelled`).
    public static func plan(_ signal: AnalysisSignal, grid: BeatGrid?, target: Time,
                            settings: MusicRemixSettings = MusicRemixSettings(),
                            progress: (Double) -> Void = { _ in }, isCancelled: () -> Bool = { false }) throws -> MusicRemixPlan {
        let s = settings.clamped
        guard let grid = grid ?? BeatDetector.analyze(signal), grid.beats.count >= 4 else { throw MusicRemixError.noBeat }
        if isCancelled() { throw MusicRemixError.cancelled }
        let f = features(signal, grid: grid, trimSilence: s.trimSilence)
        progress(0.3)
        return try plan(features: f, target: target, settings: s,
                        progress: { progress(0.3 + 0.7 * $0) }, isCancelled: isCancelled)
    }

    /// The same from the beats' profiles.
    public static func plan(features f: MusicBeatFeatures, target: Time,
                            settings: MusicRemixSettings = MusicRemixSettings(),
                            progress: (Double) -> Void = { _ in }, isCancelled: () -> Bool = { false }) throws -> MusicRemixPlan {
        let s = settings.clamped
        let N = f.beats.count, U = f.units, bpb = max(1, f.beatsPerBar)
        guard N >= 2 * bpb + 1, f.songEnd > f.songStart else { throw MusicRemixError.tooShort }
        let gaps = zip(f.beats, f.beats.dropFirst()).map { ($1 - $0).seconds }.sorted()
        let period = max(0.05, gaps[gaps.count / 2])
        let pre = max(0, (f.beats[0] - f.songStart).seconds), post = max(0, (f.songEnd - f.beats[N - 1]).seconds)
        let dur = (0..<U).map { (f.beats[$0 + 1] - f.beats[$0]).seconds }
        let song = TimeRange(start: f.songStart, duration: f.songEnd - f.songStart)
        let T = target.seconds
        let tolerance = s.toleranceBeats * period + 1e-6

        // The whole song fits: no remix needed.
        func whole() -> MusicRemixPlan {
            MusicRemixPlan(mediaID: nil, segments: [MusicRemixSegment(sourceStart: f.songStart, sourceEnd: f.songEnd)],
                           jumps: [], target: target, duration: song.duration, beat: Time(seconds: period),
                           withinTolerance: abs(song.duration.seconds - T) <= tolerance, songRange: song)
        }
        if abs(song.duration.seconds - T) <= min(tolerance, period / 2) { return whole() }

        // Where jumps may leave and land: after the intro's bars, before the outro's.
        let downbeats = (0..<N).filter { f.phase[$0] == 0 }
        guard let firstDown = downbeats.first, let lastDown = downbeats.last else { throw MusicRemixError.tooShort }
        var low = firstDown + s.keepIntroBars * bpb, high = lastDown - s.keepOutroBars * bpb
        if high - low < 2 * bpb {
            // A short song: as much of the intro and outro as leaves room for jumps.
            low = firstDown + min(s.keepIntroBars, 1) * bpb
            high = lastDown - min(s.keepOutroBars, 1) * bpb
        }
        high = min(high, N - 2)
        guard high - low >= bpb else { throw MusicRemixError.tooShort }

        // Self-similarity of units, then of jumps: the bar before and after each side.
        var sim = [Float](repeating: 0, count: U * U)
        for a in 0..<U {
            for b in a..<U {
                let v = similarity(f, a, b)
                sim[a * U + b] = v; sim[b * U + a] = v
            }
            if a % 32 == 0 {
                if isCancelled() { throw MusicRemixError.cancelled }
                progress(0.3 * Double(a) / Double(U))
            }
        }
        func context(_ p: Int, _ q: Int) -> Float {
            var sum: Float = 0, count = 0
            for k in -bpb..<bpb {
                let a = p + k, b = q + k
                guard a >= 0, b >= 0, a < U, b < U else { continue }
                sum += sim[a * U + b]; count += 1
            }
            return count > 0 ? sum / Float(count) : 0
        }
        struct Candidate { var to: Int; var cost: Float; var similarity: Float }
        var candidates = [[Candidate]](repeating: [], count: N)
        for p in low...high {
            var kept: [Candidate] = [], broken: [Candidate] = []
            for q in low...high where abs(p - q) >= bpb {
                let c = context(p, q)
                var cost = Float(s.jumpCost) + 3 * (1 - c)
                if f.phase[p] == f.phase[q] {
                    if f.phase[p] != 0 { cost += 0.6 }
                    kept.append(Candidate(to: q, cost: cost, similarity: c))
                } else {
                    cost += 4
                    broken.append(Candidate(to: q, cost: cost, similarity: c))
                }
            }
            func best(_ list: [Candidate], _ k: Int) -> [Candidate] {
                Array(list.sorted { ($0.cost, $0.to) < ($1.cost, $1.to) }.prefix(k))
            }
            // The best jumps of every distance class are needed for the length, so per distance in bars.
            var byDistance: [Int: [Candidate]] = [:]
            for c in kept { byDistance[(c.to - p) / bpb, default: []].append(c) }
            var chosen: [Candidate] = []
            for key in byDistance.keys.sorted() { chosen += best(byDistance[key]!, 2) }
            candidates[p] = chosen + best(broken, 6)
        }
        progress(0.45)

        // States: (units played n, boundary b). From b: play unit b (to b + 1), or jump to q and play unit q.
        let body = T - pre - post
        let maxLayers = Int((max(0, body) + tolerance) / max(0.02, gaps[0]) + 2)
        let layers = min(maxLayers, Int(ceil((max(0, body) + tolerance) / period)) + 2 * bpb + 2)
        guard layers >= 1 else { throw MusicRemixError.tooShort }
        guard layers <= 20 * U + 64, layers * N <= 12_000_000 else { throw MusicRemixError.tooLong }
        var back = [Int32](repeating: -1, count: (layers + 1) * N)
        var cost = [Float](repeating: .infinity, count: N), next = cost
        var time = [Double](repeating: 0, count: N), nextTime = time
        cost[0] = 0
        var finals: [(n: Int, cost: Float, time: Double)] = []
        if U == 0 { finals.append((0, 0, 0)) }
        for n in 0..<layers {
            if n % 16 == 0 {
                if isCancelled() { throw MusicRemixError.cancelled }
                progress(0.45 + 0.5 * Double(n) / Double(layers))
            }
            for i in 0..<N { next[i] = .infinity }
            let row = (n + 1) * N
            for b in 0..<(N - 1) where cost[b].isFinite {
                func relax(_ to: Int, _ c: Float, _ t: Double) {
                    if c < next[to] { next[to] = c; nextTime[to] = t; back[row + to] = Int32(b) }
                }
                relax(b + 1, cost[b], time[b] + dur[b])
                for j in candidates[b] { relax(j.to + 1, cost[b] + j.cost, time[b] + dur[j.to]) }
            }
            swap(&cost, &next); swap(&time, &nextTime)
            if cost[N - 1].isFinite { finals.append((n + 1, cost[N - 1], time[N - 1])) }
        }
        guard !finals.isEmpty else { throw MusicRemixError.tooShort }

        // The cheapest ending within the tolerance; else the nearest to the target.
        func error(_ e: (n: Int, cost: Float, time: Double)) -> Double { abs(pre + e.time + post - T) }
        let inside = finals.filter { error($0) <= tolerance }
        let pick: (n: Int, cost: Float, time: Double)
        if let best = inside.min(by: { (Double($0.cost) + 0.25 * error($0) / period, $0.n) < (Double($1.cost) + 0.25 * error($1) / period, $1.n) }) {
            pick = best
        } else {
            pick = finals.min { (error($0), $0.cost, $0.n) < (error($1), $1.cost, $1.n) }!
        }

        // Back along the path: the boundaries visited.
        var path = [N - 1]
        var b = N - 1
        for n in stride(from: pick.n, to: 0, by: -1) {
            let prev = Int(back[n * N + b])
            path.append(prev)
            b = prev
        }
        path.reverse()
        var segments: [MusicRemixSegment] = [], jumps: [MusicRemixJump] = []
        var segmentStart = f.songStart
        for i in 1..<path.count where path[i] != path[i - 1] + 1 {
            let p = path[i - 1], q = path[i] - 1
            segments.append(MusicRemixSegment(sourceStart: segmentStart, sourceEnd: f.beats[p]))
            jumps.append(MusicRemixJump(from: f.beats[p], to: f.beats[q], similarity: Double(context(p, q)),
                                        onDownbeat: f.phase[p] == 0 && f.phase[q] == 0, keepsBar: f.phase[p] == f.phase[q]))
            segmentStart = f.beats[q]
        }
        segments.append(MusicRemixSegment(sourceStart: segmentStart, sourceEnd: f.songEnd))
        let total = segments.reduce(Time.zero) { $0 + $1.duration }
        progress(1)
        return MusicRemixPlan(mediaID: nil, segments: segments, jumps: jumps, target: target, duration: total,
                              beat: Time(seconds: period), withinTolerance: abs(total.seconds - T) <= tolerance,
                              songRange: song)
    }
}

// MARK: - On the timeline

/// Where a remix should end.
public enum MusicRemixTarget: Hashable, Sendable {
    /// This long, from where the music starts.
    case duration(Time)
    /// Ending at this time on the timeline (the playhead), from where the music starts.
    case endingAt(Time)
    /// Ending where the last clip on a video track ends.
    case videoEnd
    /// Between the timeline's in and out marks (the music moves to the in mark).
    case marks
}

/// The music a remix replaces: one clip, or the pieces of an earlier remix of the same song.
public struct MusicRemixSource: Hashable, Sendable {
    public var mediaID: UUID
    public var trackIndex: Int
    /// Every clip that goes (the old remix's pieces, in order).
    public var clipIDs: [UUID]
    public var start: Time
    public var end: Time
    /// It is an earlier remix.
    public var isRemix: Bool
}

extension Project {
    /// The music a remix of this clip replaces: the clip, or, when it is a piece of an earlier remix (a group of
    /// touching clips of the same file on one track), every piece of it. `notMusic` for a clip that isn't sound on
    /// an audio track playing forwards at normal speed; `linkedToPicture` for a video's sound.
    public func musicRemixSource(of clipID: UUID) throws -> MusicRemixSource {
        let at = try located(clipID)
        let track = tracks[at.track], clip = track.clips[at.clip]
        guard track.kind == .audio, let item = mediaItem(clip.mediaID), item.kind == .audio || (item.kind == .video && item.hasAudio) else { throw MusicRemixError.notMusic }
        func plain(_ c: Clip) -> Bool { c.speed == 1 && !c.reversed && c.speedRamp == nil && !c.freeze }
        guard plain(clip) else { throw MusicRemixError.notMusic }
        guard linkedClips(of: clipID).count <= 1 else { throw MusicRemixError.linkedToPicture }
        if let g = group(of: clipID) {
            let members = groupLocations(g)
            let pieces = members.filter { $0.track == at.track }.map { track.clips[$0.clip] }.sorted { $0.start < $1.start }
            let touching = zip(pieces, pieces.dropFirst()).allSatisfy { $0.end == $1.start }
            if members.count == pieces.count, pieces.count > 1, touching,
               pieces.allSatisfy({ $0.mediaID == clip.mediaID && plain($0) && $0.linkID == nil }) {
                return MusicRemixSource(mediaID: clip.mediaID, trackIndex: at.track, clipIDs: pieces.map(\.id),
                                        start: pieces[0].start, end: pieces[pieces.count - 1].end, isRemix: true)
            }
        }
        return MusicRemixSource(mediaID: clip.mediaID, trackIndex: at.track, clipIDs: [clipID], start: clip.start,
                                end: clip.end, isRemix: false)
    }

    /// Where the remix of a clip goes on the timeline and how long it is. `noTarget` when it would end at or
    /// before its start, or there are no marks / nothing on the video tracks.
    public func musicRemixRange(of clipID: UUID, target: MusicRemixTarget) throws -> TimeRange {
        let source = try musicRemixSource(of: clipID)
        let rate = settings.frameRate
        var start = source.start, end: Time
        switch target {
        case .duration(let d): end = start + d
        case .endingAt(let t): end = t
        case .videoEnd:
            guard let last = tracks.filter({ $0.kind == .video }).flatMap(\.clips).map(\.end).max() else {
                throw MusicRemixError.noTarget
            }
            end = last
        case .marks:
            guard let i = inPoint, let o = outPoint else { throw MusicRemixError.noTarget }
            start = i; end = o
        }
        start = rate.snap(start); end = rate.snap(end)
        guard end > start + frame else { throw MusicRemixError.noTarget }
        return TimeRange(start: start, duration: end - start)
    }

    /// Puts a remix in place of the music (the clip, or every piece of an earlier remix of it): the plan's segments
    /// as clips one after the other on the same track from `start` (the music's own start when nil), on frames,
    /// grouped, each join crossfaded (`crossfade`). The pieces keep the clip's volume, mute and sound effects (and
    /// its fade in on the first piece, fade out on the last); keyframes don't carry over. `noRoom` when other clips
    /// are in the way; `trackLocked`. Gives the pieces' ids in order. One edit: undo puts the music back.
    @discardableResult
    public mutating func applyMusicRemix(_ plan: MusicRemixPlan, to clipID: UUID, at start: Time? = nil,
                                         crossfade: MusicRemixCrossfade = .short) throws -> [UUID] {
        let source = try musicRemixSource(of: clipID)
        let t = source.trackIndex
        guard !tracks[t].locked else { throw EditError.trackLocked }
        guard let item = mediaItem(source.mediaID), !plan.segments.isEmpty else { throw MusicRemixError.notMusic }
        guard var template = clip(source.clipIDs[0]) else { throw EditError.noSuchClip }
        let firstClip = template, lastClip = clip(source.clipIDs[source.clipIDs.count - 1]) ?? template
        let rate = settings.frameRate
        let origin = rate.snap(start ?? source.start)
        guard origin >= .zero else { throw EditError.outOfRange }
        return try transact { p in
            let gone = Set(source.clipIDs)
            p.tracks[t].clips.removeAll { gone.contains($0.id) }
            // Pieces on frames: each edge at the frame nearest its exact time, so rounding never adds up.
            var pieces: [Clip] = []
            var exact = 0.0
            let group = plan.segments.count > 1 ? UUID() : nil
            template.keyframes = .none
            template.transitionIn = nil
            template.linkID = nil
            template.fadeIn = .zero; template.fadeOut = .zero
            for segment in plan.segments {
                let from = origin + rate.snap(Time(seconds: exact))
                exact += segment.duration.seconds
                var to = origin + rate.snap(Time(seconds: exact))
                // Never past the end of the file.
                while to > from, segment.sourceStart + (to - from) > item.duration + Time(flicks: 64) { to -= rate.frame }
                guard to - from >= rate.frame else { continue }
                var piece = template
                piece.id = UUID()
                piece.renewEffectIDs()
                piece.start = from
                piece.duration = to - from
                piece.sourceStart = segment.sourceStart
                piece.groupID = group
                pieces.append(piece)
            }
            guard !pieces.isEmpty else { throw MusicRemixError.tooShort }
            let range = TimeRange(start: pieces[0].start, duration: pieces[pieces.count - 1].end - pieces[0].start)
            guard !p.tracks[t].clips.contains(where: { $0.range.overlaps(range) }) else { throw MusicRemixError.noRoom }
            pieces[0].fadeIn = firstClip.fadeIn
            pieces[pieces.count - 1].fadeOut = lastClip.fadeOut
            for i in pieces.indices { p.clampFades(&pieces[i]) }
            let fade: Time?
            switch crossfade {
            case .none: fade = nil
            case .short: fade = max(rate.frame, rate.floor(Time(seconds: 0.05)))
            case .beat: fade = max(rate.frame, rate.floor(plan.beat))
            }
            p.tracks[t].clips += pieces
            p.tracks[t].clips.sort { $0.start < $1.start }
            if let fade {
                for piece in pieces.dropFirst() { try p.setTransition(piece.id, Transition(kind: .crossDissolve, duration: fade)) }
            }
            p.pruneGroups()
            return pieces.map(\.id)
        }
    }
}
