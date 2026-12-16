import EditorCore
import Foundation

enum KeyframeTrack {
    case lookIntensity
    case color(ColorParameter)
    case property(ClipProperty)
    case audio(AudioEffect, EffectParameter)
    case parameter(Effect, EffectParameter)
    case mask(Mask, MaskParameter)

    var graphProperty: KeyframedProperty {
        switch self {
        case .lookIntensity: return .lutIntensity
        case let .color(parameter): return .color(parameter)
        case let .property(property): return .clip(property)
        case let .audio(effect, parameter): return .audioEffect(effect.id, parameter: parameter.key)
        case let .parameter(effect, parameter): return .effect(effect.id, parameter: parameter.key)
        case let .mask(mask, parameter): return .mask(mask.id, parameter)
        }
    }

    func keys(in clip: Clip) -> [Keyframe] {
        switch self {
        case .lookIntensity: return clip.color.lut?.intensityKeyframes ?? []
        case let .color(parameter): return clip.color.keyframes[parameter] ?? []
        case let .property(property): return clip.keyframes[property]
        case let .mask(mask, parameter): return mask[parameter].keyframes
        case let .audio(effect, parameter): return effect.parameters[parameter.key]?.keyframes ?? []
        case let .parameter(effect, parameter): return effect.parameters[parameter.key]?.keyframes ?? []
        }
    }

    func value(in clip: Clip, at time: Time) -> Double {
        switch self {
        case .lookIntensity: return clip.color.lut?.intensity(at: clip.sourceTime(at: time)) ?? 0
        case let .color(parameter): return clip.color.value(of: parameter, at: clip.sourceTime(at: time))
        case let .property(property): return clip.value(of: property, at: time)
        case let .mask(mask, parameter): return mask.value(parameter, at: clip.sourceTime(at: time))
        case let .audio(effect, parameter):
            return effect.value(parameter.key, at: clip.sourceTime(at: time))
        case let .parameter(effect, parameter):
            return effect.value(parameter.key, at: clip.sourceTime(at: time))
        }
    }

    // Called at playback rate. Inspect only the neighbours of the playhead in the sorted source keys.
    func neighbours(in clip: Clip, at time: Time, project: Project) -> (previous: Time?, current: Keyframe?, next: Time?) {
        // The two position channels share their times and use X for timing along a motion path.
        if case .property(.y) = self, clip.keyframes.motionPath != nil {
            return Self.neighbours(clip.keyframes.x, in: clip, at: time, project: project)
        }
        return Self.neighbours(keys(in: clip), in: clip, at: time, project: project)
    }

    static func neighbours(_ keys: [Keyframe], in clip: Clip, at time: Time,
                           project: Project) -> (previous: Time?, current: Keyframe?, next: Time?) {
        let rate = project.settings.frameRate
        let source = clip.sourceTime(at: time)
        var low = 0, high = keys.count
        while low < high {
            let middle = (low + high) / 2
            if keys[middle].time < source { low = middle + 1 } else { high = middle }
        }
        let current = [low - 1, low].first {
            keys.indices.contains($0) && (clip.start...clip.end).contains(time)
                && Self.position(keys[$0], in: clip) != nil
                && project.hasKeyframe([keys[$0]], of: clip, at: time)
        }
        func adjacent(from index: Int, by step: Int) -> Time? {
            var i = index
            while keys.indices.contains(i) {
                // Stop at the trim instead of walking every hidden tracking key each frame.
                if step < 0 && keys[i].time < clip.sourceStart { return nil }
                if step > 0 && keys[i].time > clip.sourceRange.end { return nil }
                guard let position = Self.position(keys[i], in: clip) else { i += step; continue }
                let frame = rate.snap(position)
                if frame != time { return frame }
                i += step
            }
            return nil
        }
        let before = adjacent(from: low - 1, by: -1)
        let after = adjacent(from: low, by: 1)
        return (clip.reversed ? after : before, current.map { keys[$0] }, clip.reversed ? before : after)
    }

    // A trim can leave keys beyond the visible source interval. Keep them for interpolation,
    // but never send the playhead to a different clip when stepping between visible keys.
    static func position(_ key: Keyframe, in clip: Clip) -> Time? {
        guard clip.speed > 0, key.time >= clip.sourceStart, key.time <= clip.sourceRange.end else { return nil }
        return timelineTime(key.time, in: clip)
    }

    /// Only called for verified in-trim source keys. A slow-motion inverse
    /// can round a true end key a few flicks outside the timeline interval.
    private static func timelineTime(_ source: Time, in clip: Clip) -> Time {
        let time = clip.timelineTime(atSource: source)
        if time > clip.end, clip.sourceTime(at: clip.end) == source { return clip.end }
        if time < clip.start, clip.sourceTime(at: clip.start) == source { return clip.start }
        return time
    }

    // Retiming and different settings can put multiple source keys on the same display frame.
    static func destinations(_ times: some Sequence<Time>, in clip: Clip, rate: FrameRate) -> [Time] {
        let visible = clip.start...clip.end
        return Set(times.filter(visible.contains).map(rate.snap).filter(visible.contains)).sorted()
    }

    /// Nonempty channels only. Swift arrays share their storage with the
    /// mounted clip until edited. No per-key work on this path.
    static func channels(in clip: Clip) -> [[Keyframe]] {
        var tracks: [[Keyframe]] = []
        func include(_ keys: [Keyframe]) {
            if !keys.isEmpty { tracks.append(keys) }
        }
        for property in ClipProperty.allCases { include(clip.keyframes[property]) }
        for keys in clip.color.keyframes.values { include(keys) }
        if let lut = clip.color.lut { include(lut.intensityKeyframes) }
        for effect in clip.audioEffects {
            for parameter in effect.parameters.values { include(parameter.keyframes) }
        }
        for effect in clip.effects {
            for parameter in effect.parameters.values { include(parameter.keyframes) }
        }
        for shape in clip.graphic?.shapes ?? [] {
            for parameter in shape.parameters.values { include(parameter.keyframes) }
        }
        for mask in clip.masks {
            for parameter in MaskParameter.allCases { include(mask[parameter].keyframes) }
        }
        return tracks
    }

    static func positions(in clip: Clip) -> Set<Time> {
        positions(channels(in: clip), in: clip)
    }

    /// Tracking often keys several parameters at the exact same instant.
    /// Invert the speed ramp once per source time. Different source times
    /// can still land on one flick, so keep the final set as well.
    static func positions(_ channels: [[Keyframe]], in clip: Clip) -> Set<Time> {
        guard clip.speed > 0, !channels.isEmpty else { return [] }
        let end = clip.sourceRange.end
        var source = Set<Time>()
        for keys in channels {
            for key in keys where key.time >= clip.sourceStart && key.time <= end {
                source.insert(key.time)
            }
        }
        return Set(source.lazy.map { timelineTime($0, in: clip) })
    }
}
