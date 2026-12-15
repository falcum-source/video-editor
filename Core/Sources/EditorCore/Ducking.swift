import Foundation

// Auto ducking: the music goes down while someone speaks. The dialogue track's level is read from the waveforms
// of its media (the same data the timeline draws), times each clip's volume; where it stays above a threshold is
// speech (with hysteresis: it must fall further, for `hold`, before speech is over). Then volume keyframes are
// written on the music track's clips: down over `attack` before each stretch of speech, back up over `release`
// after it. The music clips' keyframes outside those windows stay as they were; inside them the old volume curve
// is kept, lowered. One edit (one undo step in the app).

/// How auto ducking hears speech and lowers the music.
public struct DuckingSettings: Hashable, Codable, Sendable {
    /// How much quieter the music gets under speech, in dB (12: to a quarter of its loudness).
    public var amount: Double
    /// The dialogue level that starts speech, in dB below full scale (peaks; −30 by default).
    public var threshold: Double
    /// How far under `threshold` the level must fall before speech can end, in dB, so speech hovering around the
    /// threshold doesn't make the music bob.
    public var hysteresis: Double
    /// How long the dialogue must stay quiet before the music comes back up; shorter pauses stay ducked.
    public var hold: Time
    /// How long the music takes to go down (it starts that long before the speech).
    public var attack: Time
    /// How long the music takes to come back up after the hold.
    public var release: Time
    /// Sounds shorter than this (a click, a breath) don't count as speech.
    public var minimumSpeech: Time

    public init(amount: Double = 12, threshold: Double = -30, hysteresis: Double = 6,
                hold: Time = Time(seconds: 0.3), attack: Time = Time(seconds: 0.25), release: Time = Time(seconds: 0.5),
                minimumSpeech: Time = Time(seconds: 0.1)) {
        self.amount = amount; self.threshold = threshold; self.hysteresis = hysteresis
        self.hold = hold; self.attack = attack; self.release = release; self.minimumSpeech = minimumSpeech
    }

    /// The music's gain under speech, 0…1.
    public var duckedGain: Double { pow(10, -max(0, amount.isFinite ? amount : 0) / 20) }
}

public enum Ducking {
    /// How often the dialogue's level is read.
    public static let step = Time(seconds: 0.02)

    /// Stretches of speech in a level curve: `levels[i]` is the level in dB from `start + i × step`. Snapped
    /// outwards to frames, and stretches closer than `attack + release` joined (so the music doesn't come up only
    /// to go down again straight away).
    public static func speechRegions(levels: [Double], start: Time, step: Time, settings: DuckingSettings,
                                     frameRate: FrameRate) -> [TimeRange] {
        var found: [TimeRange] = []
        var open: Time?
        var lastLoud = Time.zero
        func close() {
            if let o = open, lastLoud - o >= settings.minimumSpeech {
                found.append(TimeRange(start: o, end: lastLoud + max(.zero, settings.hold)))
            }
            open = nil
        }
        for (i, level) in levels.enumerated() {
            let t = start + Time(flicks: Int64(i) * step.flicks)
            let db = level.isFinite ? level : -.infinity
            if db >= settings.threshold || (open != nil && db >= settings.threshold - max(0, settings.hysteresis)) {
                if open == nil { open = t }
                lastLoud = t + step
            } else if open != nil, t - lastLoud >= max(.zero, settings.hold) {
                close()
            }
        }
        close()
        var out: [TimeRange] = []
        let gap = max(.zero, settings.attack) + max(.zero, settings.release)
        for r in found {
            var r = TimeRange(start: max(.zero, frameRate.floor(r.start)), end: frameRate.ceil(r.end))
            if let last = out.last, r.start - last.end < gap {
                r = TimeRange(start: last.start, end: max(last.end, r.end))
                out.removeLast()
            }
            out.append(r)
        }
        return out
    }

    /// The music's gain at a time, 1 away from speech, `duckedGain` under it, in straight lines between.
    public static func gain(at t: Time, regions: [TimeRange], settings: DuckingSettings) -> Double {
        let low = settings.duckedGain
        var g = 1.0
        for r in regions {
            let down = r.start - max(.zero, settings.attack), up = r.end + max(.zero, settings.release)
            guard t > down, t < up else { continue }
            var v = low
            if t < r.start { v = 1 - (1 - low) * Double((t - down).flicks) / Double((r.start - down).flicks) }
            if t > r.end { v = low + (1 - low) * Double((t - r.end).flicks) / Double((up - r.end).flicks) }
            g = min(g, v)
        }
        return g
    }
}

extension Waveform {
    /// The loudest sample between two times of the sound, 0…1 (from the finest level).
    public func peak(in range: TimeRange) -> Float {
        guard let level = levels.first, sampleRate > 0, !level.high.isEmpty, range.duration > .zero else { return 0 }
        let per = Double(level.samplesPerPeak)
        let a = max(0, Int((range.start.seconds * sampleRate / per).rounded(.down)))
        let b = min(level.high.count, max(a + 1, Int((range.end.seconds * sampleRate / per).rounded(.up))))
        guard a < b else { return 0 }
        var loudest = 0
        for i in a..<b { loudest = max(loudest, abs(Int(level.low[i])), abs(Int(level.high[i]))) }
        return Float(loudest) / 127
    }
}

extension Project {
    /// A track's level over the timeline in dB, every `step` from zero to the track's end: the loudest sample of
    /// the clip there (from its media's waveform) times the clip's volume. Silence (−∞) where nothing plays, a
    /// clip or the track is muted, or a waveform is missing.
    public func trackLevels(_ trackID: UUID, waveforms: [UUID: Waveform], step: Time = Ducking.step) throws -> [Double] {
        let t = try trackIndex(trackID)
        let track = tracks[t]
        guard step > .zero, !track.muted else { return [] }
        let count = Int((track.end.flicks + step.flicks - 1) / step.flicks)
        var out = [Double](repeating: -.infinity, count: max(0, count))
        var c = 0
        for i in out.indices {
            let time = Time(flicks: Int64(i) * step.flicks)
            while c < track.clips.count, track.clips[c].end <= time { c += 1 }
            guard c < track.clips.count, track.clips[c].start <= time else { continue }
            let clip = track.clips[c]
            guard !clip.muted, playsOwnSound(clip), let wave = waveforms[clip.mediaID] else { continue }
            let level = Double(wave.peak(in: TimeRange(start: clip.sourceTime(at: time), duration: step.scaled(by: clip.speed))))
                * max(0, clip.volume(at: time))
            out[i] = level > 0 ? 20 * log10(level) : -.infinity
        }
        return out
    }

    /// Lowers the music track under the speech on the dialogue track (see the top of Ducking.swift). `waveforms`:
    /// the dialogue media's waveforms, by media id. Gives the stretches of speech found (none: nothing changes).
    /// `trackLocked` when the music track is locked, `noSuchTrack` for a missing track or the same track twice.
    @discardableResult
    public mutating func autoDuck(dialogueTrack: UUID, musicTrack: UUID, waveforms: [UUID: Waveform],
                                  settings: DuckingSettings = DuckingSettings()) throws -> [TimeRange] {
        let m = try trackIndex(musicTrack)
        guard dialogueTrack != musicTrack else { throw EditError.noSuchTrack }
        guard !tracks[m].locked else { throw EditError.trackLocked }
        let levels = try trackLevels(dialogueTrack, waveforms: waveforms)
        let regions = Ducking.speechRegions(levels: levels, start: .zero, step: Ducking.step, settings: settings,
                                            frameRate: self.settings.frameRate)
        guard !regions.isEmpty else { return [] }
        let attack = max(.zero, settings.attack), release = max(.zero, settings.release)
        for i in tracks[m].clips.indices {
            let clip = tracks[m].clips[i]
            guard playsOwnSound(clip) else { continue }
            // The windows where the volume changes, inside the clip.
            let windows = regions.compactMap { r -> TimeRange? in
                let w = TimeRange(start: max(clip.start, r.start - attack), end: min(clip.end, r.end + release))
                return w.duration > .zero ? w : nil
            }
            guard !windows.isEmpty else { continue }
            let old = clip.keyframes.volume
            func timeline(_ k: Keyframe) -> Time { clip.start + (k.time - clip.sourceStart).scaled(by: 1 / clip.speed) }
            // By source time. Keyframes outside the windows stay as they are, easing and all.
            var points: [Time: Keyframe] = [:]
            for k in old where !windows.contains(where: { timeline(k) >= $0.start && timeline(k) <= $0.end }) {
                points[k.time] = k
            }
            for w in windows {
                var times: Set<Time> = [w.start, w.end]
                for r in regions {
                    for t in [r.start, r.end] where t > w.start && t < w.end { times.insert(t) }
                }
                for k in old where timeline(k) > w.start && timeline(k) < w.end { times.insert(timeline(k)) }
                for t in times {
                    let value = clip.volume(at: t) * Ducking.gain(at: t, regions: regions, settings: settings)
                    let source = clip.sourceTime(at: t)
                    points[source] = Keyframe(time: source, value: min(max(value, ClipProperty.volume.range.lowerBound),
                                                                       ClipProperty.volume.range.upperBound))
                }
            }
            tracks[m].clips[i].keyframes.volume = points.values.sorted { $0.time < $1.time }
        }
        return regions
    }
}
