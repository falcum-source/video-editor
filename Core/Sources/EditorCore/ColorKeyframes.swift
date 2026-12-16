import Foundation

// The colour correction's numbers that can be animated: the basic correction, Lumetri's tone, the creative section's
// vibrance, faded film and sharpen, and the grade's vignette. Their keyframes are in `ColorAdjustment.keyframes`
// (source time, like every clip keyframe), written only when there are some, so older files are unchanged. A renderer
// draws `color.at(sourceTime)`, the correction with every animated number taken at that frame.

/// A number of a clip's colour that can have keyframes.
public enum ColorParameter: String, Codable, CaseIterable, Hashable, Sendable {
    case exposure, contrast, saturation, temperature, tint
    case highlights, shadows, whites, blacks
    case vibrance, fadedFilm, sharpen
    case vignetteAmount, vignetteMidpoint, vignetteRoundness, vignetteFeather

    public var title: String {
        switch self {
        case .exposure: return "Exposure"
        case .contrast: return "Contrast"
        case .saturation: return "Saturation"
        case .temperature: return "Temperature"
        case .tint: return "Tint"
        case .highlights: return "Highlights"
        case .shadows: return "Shadows"
        case .whites: return "Whites"
        case .blacks: return "Blacks"
        case .vibrance: return "Vibrance"
        case .fadedFilm: return "Faded film"
        case .sharpen: return "Sharpen"
        case .vignetteAmount: return "Vignette amount"
        case .vignetteMidpoint: return "Vignette midpoint"
        case .vignetteRoundness: return "Vignette roundness"
        case .vignetteFeather: return "Vignette feather"
        }
    }

    /// The range its correction keeps it in.
    public var range: ClosedRange<Double> {
        switch self {
        case .exposure: return -3...3
        case .contrast, .saturation: return 0...2
        case .fadedFilm, .vignetteMidpoint, .vignetteFeather: return 0...1
        default: return -1...1
        }
    }

    /// Its value without keyframes.
    public func value(in c: ColorAdjustment) -> Double {
        switch self {
        case .exposure: return c.exposure
        case .contrast: return c.contrast
        case .saturation: return c.saturation
        case .temperature: return c.temperature
        case .tint: return c.tint
        case .highlights: return c.grade.tone.highlights
        case .shadows: return c.grade.tone.shadows
        case .whites: return c.grade.tone.whites
        case .blacks: return c.grade.tone.blacks
        case .vibrance: return c.grade.creative.vibrance
        case .fadedFilm: return c.grade.creative.fadedFilm
        case .sharpen: return c.grade.creative.sharpen
        case .vignetteAmount: return c.grade.vignette.amount
        case .vignetteMidpoint: return c.grade.vignette.midpoint
        case .vignetteRoundness: return c.grade.vignette.roundness
        case .vignetteFeather: return c.grade.vignette.feather
        }
    }

    public func set(_ v: Double, in c: inout ColorAdjustment) {
        switch self {
        case .exposure: c.exposure = v
        case .contrast: c.contrast = v
        case .saturation: c.saturation = v
        case .temperature: c.temperature = v
        case .tint: c.tint = v
        case .highlights: c.grade.tone.highlights = v
        case .shadows: c.grade.tone.shadows = v
        case .whites: c.grade.tone.whites = v
        case .blacks: c.grade.tone.blacks = v
        case .vibrance: c.grade.creative.vibrance = v
        case .fadedFilm: c.grade.creative.fadedFilm = v
        case .sharpen: c.grade.creative.sharpen = v
        case .vignetteAmount: c.grade.vignette.amount = v
        case .vignetteMidpoint: c.grade.vignette.midpoint = v
        case .vignetteRoundness: c.grade.vignette.roundness = v
        case .vignetteFeather: c.grade.vignette.feather = v
        }
    }
}

extension ColorAdjustment {
    /// A number's value at a source time (its keyframes, else its value), inside its range.
    public func value(of p: ColorParameter, at sourceTime: Time) -> Double {
        let v = Keyframe.value(keyframes[p] ?? [], at: sourceTime, fallback: p.value(in: self))
        return min(max(v, p.range.lowerBound), p.range.upperBound)
    }

    /// The correction at a source time: every animated number at its value there, and no keyframes.
    public func at(_ sourceTime: Time) -> ColorAdjustment {
        guard !keyframes.isEmpty else { return self }
        var out = self
        out.keyframes = [:]
        for (p, keys) in keyframes where !keys.isEmpty { p.set(value(of: p, at: sourceTime), in: &out) }
        return out
    }

    /// Keyframes kept in their ranges, sorted with no time twice; empty lists left out.
    static func clampedKeyframes(_ all: [ColorParameter: [Keyframe]]) -> [ColorParameter: [Keyframe]] {
        var out: [ColorParameter: [Keyframe]] = [:]
        for (p, list) in all {
            var keys = list.filter { $0.value.isFinite }.map { k -> Keyframe in
                var k = k; k.value = min(max(k.value, p.range.lowerBound), p.range.upperBound); k.easing = k.easing.normalized
                return k
            }
            keys.sort { $0.time < $1.time }
            var unique: [Keyframe] = []
            for k in keys { if unique.last?.time == k.time { unique[unique.count - 1] = k } else { unique.append(k) } }
            if !unique.isEmpty { out[p] = unique }
        }
        return out
    }
}

extension Project {
    private func colorClip(_ clipID: UUID) throws -> (track: Int, clip: Int) {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        return at
    }

    /// Sets a colour number. Without keyframes it sets the value; with keyframes it sets (adds or replaces) the
    /// keyframe at `time` (a timeline time inside the clip). Kept inside its range.
    public mutating func setColorValue(_ p: ColorParameter, _ value: Double, of clipID: UUID, at time: Time?) throws {
        let at = try colorClip(clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard value.isFinite else { throw EditError.outOfRange }
        let v = min(max(value, p.range.lowerBound), p.range.upperBound)
        var color = clip.color
        if var keys = color.keyframes[p], !keys.isEmpty {
            guard let time else { throw EditError.outOfRange }
            keys.set(at: try keyframeTime(clip, time), value: v, easing: nil,
                     tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
            color.keyframes[p] = keys
        } else {
            p.set(v, in: &color)
        }
        tracks[at.track].clips[at.clip].color = color
    }

    /// Turns animation of a colour number on (a first keyframe at `time` with its value now) or off (it keeps the
    /// value it has at `time`).
    public mutating func setColorKeyframing(_ p: ColorParameter, _ on: Bool, of clipID: UUID, at time: Time) throws {
        let at = try colorClip(clipID)
        let clip = tracks[at.track].clips[at.clip]
        var color = clip.color
        guard on != !(color.keyframes[p] ?? []).isEmpty else { return }
        if on {
            color.keyframes[p] = [Keyframe(time: try keyframeTime(clip, time), value: p.value(in: color))]
        } else {
            let t = settings.frameRate.snap(time).clamped(clip.start, clip.end)
            p.set(color.value(of: p, at: clip.sourceTime(at: t)), in: &color)
            color.keyframes[p] = nil
        }
        tracks[at.track].clips[at.clip].color = color
    }

    /// Changes how a colour number goes on from its keyframe at a timeline time, keeping its value. Nothing happens
    /// when there is no keyframe there.
    public mutating func setColorKeyframeEasing(_ p: ColorParameter, _ easing: Easing, of clipID: UUID, at time: Time) throws {
        let at = try colorClip(clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var keys = clip.color.keyframes[p] else { return }
        keys.setEasing(easing, at: clip.sourceTime(at: settings.frameRate.snap(time)),
                       tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        tracks[at.track].clips[at.clip].color.keyframes[p] = keys
    }

    /// Removes a colour number's keyframe at a timeline time (if there is one there). Taking the last one away
    /// leaves the number at that keyframe's value.
    public mutating func removeColorKeyframe(_ p: ColorParameter, of clipID: UUID, at time: Time) throws {
        let at = try colorClip(clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var keys = clip.color.keyframes[p] else { return }
        let last = keys.count == 1 ? keys[0].value : nil
        keys.remove(at: clip.sourceTime(at: settings.frameRate.snap(time)),
                    tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        var color = clip.color
        if keys.isEmpty {
            color.keyframes[p] = nil
            if let last { p.set(last, in: &color) }
        } else {
            color.keyframes[p] = keys
        }
        tracks[at.track].clips[at.clip].color = color
    }

    /// What is wrong with a clip's colour keyframes, for `problems()`.
    func colorKeyframeProblems(_ clip: Clip, on track: Track) -> [String] {
        var out: [String] = []
        for (p, keys) in clip.color.keyframes where keys.isEmpty || !keys.isSound(in: p.range) {
            out.append("\(p.rawValue) colour keyframes empty, out of order or out of range on \(track.name)")
        }
        return out
    }
}
