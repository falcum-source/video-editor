import Foundation

// Dead-air removal (jump cuts), as in Premiere's "Remove silence" or Descript: stretches where the timeline is
// quieter than a threshold for long enough are found, shown as a preview, then cut out and the gaps closed, on every
// unlocked track and the tracks of clips linked to what is cut (so picture and sound stay together), as one edit.
//
// The level is the timeline's own: for each track heard (not muted, soloed if any is), the loudest sample of the
// clip playing there (its media's waveform peaks) times the clip's volume (`trackLevels`, as auto ducking reads
// it); the loudest track counts. Waveform peaks are 8-bit, so −42 dBFS is the quietest level told apart from
// digital silence: a threshold below that finds only true silence. A transcript isn't needed (filler and pause
// removal, TranscriptEdits.swift, uses the words; this uses the sound alone). The cut itself is
// `extract(ranges:)`, the same as deleting words.

/// What counts as silence.
public struct SilenceSettings: Hashable, Codable, Sendable {
    /// Quieter than this (dBFS, peak) is silence. −40 suits speech recorded close to a microphone.
    public var threshold: Double = -40
    /// Silences shorter than this stay (pauses between words and sentences).
    public var minLength: Time = Time(seconds: 0.5)
    /// Kept of each silence on both sides, so speech isn't clipped and the cut breathes.
    public var padding: Time = Time(seconds: 0.1)
    /// A sound shorter than this inside a silence (a click, a breath) doesn't break it.
    public var ignoreSoundsShorterThan: Time = Time(seconds: 0.05)
    /// How finely the level is read.
    public var step: Time = Time(seconds: 0.01)

    public init(threshold: Double = -40, minLength: Time = Time(seconds: 0.5), padding: Time = Time(seconds: 0.1),
                ignoreSoundsShorterThan: Time = Time(seconds: 0.05)) {
        self.threshold = threshold; self.minLength = minLength; self.padding = padding
        self.ignoreSoundsShorterThan = ignoreSoundsShorterThan
    }

    /// Usable values: threshold −90…0 dB, lengths not negative, a step of 5…100 ms.
    public var clamped: SilenceSettings {
        var s = self
        s.threshold = threshold.isFinite ? min(max(threshold, -90), 0) : -40
        s.minLength = max(.zero, minLength)
        s.padding = max(.zero, padding)
        s.ignoreSoundsShorterThan = max(.zero, ignoreSoundsShorterThan)
        s.step = step.clamped(Time(seconds: 0.005), Time(seconds: 0.1))
        return s
    }

    /// The range offered in the interface for the threshold.
    public static let thresholdRange: ClosedRange<Double> = -70...(-10)
}

public enum SilenceDetector {
    /// The silences in a level curve (`levels[i]` in dB from `start + i × step`; −∞ for nothing): runs below the
    /// threshold at least `minLength` long (short sounds inside ignored), shrunk by the padding on each side (not at
    /// the curve's very start and end, where there is nothing to keep), on whole frames, at least a frame long.
    public static func silences(levels: [Double], start: Time, step: Time, settings: SilenceSettings,
                                frameRate: FrameRate) -> [TimeRange] {
        let s = settings.clamped
        guard step > .zero, !levels.isEmpty else { return [] }
        func time(_ i: Int) -> Time { start + Time(flicks: Int64(i) * step.flicks) }
        // Runs of silence, as index ranges.
        var runs: [Range<Int>] = []
        var from: Int? = nil
        for (i, level) in levels.enumerated() {
            let quiet = !(level > s.threshold)   // NaN counts as quiet
            if quiet { if from == nil { from = i } } else if let f = from { runs.append(f..<i); from = nil }
        }
        if let f = from { runs.append(f..<levels.count) }
        // Short sounds between silences don't count.
        var merged: [Range<Int>] = []
        for r in runs {
            if let last = merged.last, time(r.lowerBound) - time(last.upperBound) < s.ignoreSoundsShorterThan {
                merged[merged.count - 1] = last.lowerBound..<r.upperBound
            } else {
                merged.append(r)
            }
        }
        let end = time(levels.count)
        var out: [TimeRange] = []
        for r in merged {
            let a = time(r.lowerBound), b = time(r.upperBound)
            guard b - a >= s.minLength, b - a > .zero else { continue }
            let from = a <= start ? a : a + s.padding
            let to = b >= end ? b : b - s.padding
            let cutStart = frameRate.ceil(from), cutEnd = frameRate.floor(to)
            if cutEnd - cutStart >= frameRate.frame { out.append(TimeRange(start: cutStart, end: cutEnd)) }
        }
        return out
    }
}

extension Project {
    /// The timeline's level in dB every `step` from zero to its end: the loudest of the tracks heard (`trackIDs`
    /// only, when given). See the top of SilenceRemoval.swift.
    public func timelineLevels(waveforms: [UUID: Waveform], tracks trackIDs: [UUID]? = nil,
                               step: Time = Time(seconds: 0.01)) -> [Double] {
        guard step > .zero else { return [] }
        let count = Int((duration.flicks + step.flicks - 1) / step.flicks)
        var out = [Double](repeating: -.infinity, count: max(0, count))
        for track in tracks where isAudible(track) {
            if let only = trackIDs, !only.contains(track.id) { continue }
            guard let levels = try? trackLevels(track.id, waveforms: waveforms, step: step) else { continue }
            for (i, l) in levels.enumerated() where i < out.count && l > out[i] { out[i] = l }
        }
        return out
    }

    /// The silences on the timeline (inside `within` when given), as cuts to preview and pass to `removeSilences`.
    /// `waveforms`: the media's waveforms by media id (a file without one counts as silent).
    public func findSilences(waveforms: [UUID: Waveform], settings: SilenceSettings = SilenceSettings(),
                             tracks trackIDs: [UUID]? = nil, within: TimeRange? = nil) -> [TimeRange] {
        let s = settings.clamped
        let levels = timelineLevels(waveforms: waveforms, tracks: trackIDs, step: s.step)
        var found = SilenceDetector.silences(levels: levels, start: .zero, step: s.step, settings: s,
                                             frameRate: self.settings.frameRate)
        // The curve runs a little past the end (whole steps): no cut goes beyond the timeline.
        found = found.compactMap { r in
            let b = min(r.end, duration)
            return b > r.start ? TimeRange(start: r.start, end: b) : nil
        }
        if let within {
            let rate = self.settings.frameRate
            found = found.compactMap { r in
                let a = max(r.start, rate.ceil(within.start)), b = min(r.end, rate.floor(within.end))
                return b - a >= frame ? TimeRange(start: a, end: b) : nil
            }
        }
        return found
    }

    /// Cuts the silences out and closes the gaps (`extract(ranges:tracks:)`): every unlocked track, or only
    /// `tracks`, and the tracks of clips linked to what is cut. Gives what was cut (timeline before the edit).
    @discardableResult
    public mutating func removeSilences(_ ranges: [TimeRange], tracks trackIDs: [UUID]? = nil) throws -> [TimeRange] {
        try extract(ranges: ranges, tracks: trackIDs)
    }
}
