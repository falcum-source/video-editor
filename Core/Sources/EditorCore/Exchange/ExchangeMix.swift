import Foundation

extension ExchangeContext {
    /// Ask the playback mixer about the original lane, including when a
    /// camera's audio has just been moved into a separate XML sound clip.
    mutating func routeSound(_ track: inout Track, on owner: Track, mixer: Project) {
        guard !track.clips.isEmpty else { return }
        let paths = mixer.mixPaths(for: owner)
        if paths.isEmpty {
            // Premiere can keep an exact zero fader, including its zeroed
            // clip keys. Other silences need a disabled track or clip.
            if format != .xmeml || track.volume != 0 { track.muted = true }
            if !owner.muted, mixer.hasSolo || owner.volume != 0 {
                warnings.note("Tracks silenced by the mixer stay silent. Check solo and routing before unmuting", owner.name)
            }
        } else {
            if paths.count > 1 || paths[0].send != nil {
                warnings.note("Sends aren’t separate in this file. Only one audible path per clip is included", owner.name)
            }
            let unportable = paths.contains { path in
                path.hasEffects || path.stages.contains { stage in
                    !stage.panKeyframes.isEmpty || (stage.pan != 0 && stage.strip != .track(owner.id))
                }
            }
            if unportable {
                warnings.note("Mixer effects and pan changes won’t transfer. Check the mix", owner.name)
            }
            if paths.contains(where: { $0.stages.contains { !$0.gainKeyframes.isEmpty } }) {
                track.volume = 1
                let clips = track.clips
                track.clips = clips.indices.flatMap { i -> [Clip] in
                    let clip = clips[i]
                    guard !clip.muted, clip.isEnabled else { return [clip] }
                    let hasTransition = clip.transitionIn != nil || (i + 1 < clips.count && clips[i + 1].transitionIn != nil)
                    return routeAutomatedSound(clip, paths: paths, hasTransition: hasTransition)
                }
            } else {
                // Dry output first, otherwise the first live send. A pre-fader
                // send still plays when the channel fader is all the way down.
                track.volume = paths[0].gain
                track.pan = paths[0].stages[0].pan
            }
        }
        if format != .xmeml {
            for i in track.clips.indices {
                let keys = track.clips[i].keyframes.volume
                if keys.isEmpty ? track.clips[i].volume == 0 : keys.allSatisfy({ $0.value == 0 }) {
                    track.clips[i].muted = true
                }
            }
        }
        if format == .edl {
            // EDL has no enabled flag. Leave the slot in place for channel
            // numbering, but never turn a disabled microphone into an event.
            let count = track.clips.count
            if track.muted { track.clips.removeAll() }
            else { track.clips.removeAll { $0.muted || !$0.isEnabled } }
            if count != track.clips.count { warnings.note("EDL omits silent audio", owner.name) }
        }
    }

    private mutating func routeAutomatedSound(_ original: Clip, paths: [MixPath], hasTransition: Bool) -> [Clip] {
        var clip = original
        // A path can play elsewhere in the project yet be silent throughout
        // this particular cut. Prefer one that stays audible, if available.
        var selected: ExchangeGain?
        for path in paths {
            let gain = ExchangeGain(path, over: clip.range)
            if gain.minimum > 0 { selected = gain; break }
            if selected == nil, gain.factor > 0 { selected = gain }
        }
        guard let gain = selected else {
            clip.muted = true
            warnings.note("Mixer automation silences these clips", label(clip))
            return [clip]
        }
        var factor = gain.factor
        if !gain.keys.isEmpty {
            let hasSilence = zip(gain.keys, gain.keys.dropFirst()).contains { $0.value == 0 && $1.value == 0 }
            let needsSplit = format == .fcpxml && hasSilence
            let canSplit = !hasTransition && clip.fadeIn == .zero && clip.fadeOut == .zero
            // A rounded source key can reopen one side of a short mute.
            let exactKeys = format != .xmeml || gain.keys.allSatisfy {
                let source = clip.sourceTime(at: $0.time)
                return project.settings.frameRate.snap(source) == source
            }
            let steady = clip.speedRamp == nil && !clip.freeze && (format == .xmeml || !clip.reversed)
            let canAnimate = format != .edl && exactKeys && steady && !gain.complex && clip.keyframes.volume.isEmpty &&
                !project.isCompoundClip(clip) && (!needsSplit || canSplit)
            if canAnimate {
                let base = clip.volume * factor
                let keys = gain.keys.map {
                    Keyframe(time: clip.sourceTime(at: $0.time), value: base * $0.value)
                }
                clip.keyframes.volume = clip.reversed ? keys.reversed() : keys
                clip.volume = base * gain.keys[0].value
                if needsSplit { return gain.sections(of: clip) }
                return [clip]
            }
            // Overlapping volume curves, remaps or an EDL can lose an
            // intentional mute. Never reopen that section at a static level.
            factor = gain.minimum
            if factor == 0 {
                clip.muted = true
                warnings.note("Mixer automation can’t transfer. These clips were silenced to preserve mutes", label(clip))
                return [clip]
            }
            if format != .edl {
                warnings.note("Mixer automation can’t transfer. The lowest fader levels were used", label(clip))
            }
        }
        clip.volume *= factor
        for i in clip.keyframes.volume.indices { clip.keyframes.volume[i].value *= factor }
        return [clip]
    }
}

/// One varying linear fader can be represented exactly as clip gain keys.
/// Other faders on the route may be constant just for this clip's duration.
private struct ExchangeGain {
    var factor = 1.0
    var minimum = 1.0
    var keys: [Keyframe] = []
    var complex = false

    init(_ path: MixPath, over range: TimeRange) {
        for stage in path.stages {
            let all = stage.gainKeyframes
            if all.count < 2 {
                let gain = all.first?.value ?? stage.gain
                factor *= gain
                minimum *= gain
                continue
            }
            let start = Keyframe.segmentIndex(all, at: range.start)
            let relevant = all[start...].prefix { $0.time < range.end }
            var points = [Keyframe(time: range.start, value: Keyframe.value(all, at: range.start, fallback: stage.gain))]
            points += relevant.filter { $0.time > range.start }
            points.append(Keyframe(time: range.end, value: Keyframe.value(all, at: range.end, fallback: stage.gain)))
            let low = points.map(\.value).min()!
            minimum *= low
            if points.allSatisfy({ $0.value == low }) {
                factor *= low
            } else {
                if !keys.isEmpty || relevant.contains(where: { $0.easing != .linear || $0.temporal != nil }) {
                    complex = true
                }
                keys = points
            }
        }
    }

    /// Final Cut's lowest keyframe is −96 dB. Give a genuinely silent
    /// interval a disabled piece, leaving the neighbouring fades in place.
    func sections(of clip: Clip) -> [Clip] {
        var result: [Clip] = []
        var start = 0
        var silent = keys[0].value == 0 && keys[1].value == 0
        for end in 1..<keys.count {
            let last = end == keys.count - 1
            let nextSilent = !last && keys[end].value == 0 && keys[end + 1].value == 0
            guard last || silent != nextSilent else { continue }
            var part = clip
            part.id = UUID()
            part.linkID = nil
            part.rewindow(from: keys[start].time - clip.start, to: keys[end].time - clip.start)
            part.start = keys[start].time
            part.duration = keys[end].time - part.start
            part.muted = silent
            part.volume = clip.keyframes.volume[start].value
            part.keyframes.volume = silent ? [] : Array(clip.keyframes.volume[start...end])
            result.append(part)
            start = end
            silent = nextSilent
        }
        return result
    }
}
