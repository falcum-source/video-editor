import EditorCore

/// Mixer automation survives shortening the timeline. Seeking beyond its end
/// would leave Next enabled indefinitely on the same frame.
struct MixerKeyframeNavigation {
    let previous: Keyframe?
    let current: Keyframe?
    let next: Keyframe?
    let beyondEnd: Bool

    init(_ keys: [Keyframe], at time: Time, rate: FrameRate, duration: Time) {
        let at = rate.snap(time)
        let end = rate.snap(duration)
        beyondEnd = keys.last.map { rate.snap($0.time) > end } ?? false

        // Mixer keys are sorted. During playback only the two surrounding
        // frames matter, even on a long recorded pass.
        var lower = 0, upper = keys.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if rate.snap(keys[middle].time) < at { lower = middle + 1 }
            else { upper = middle }
        }
        previous = lower > 0 ? keys[lower - 1] : nil
        current = lower < keys.count && rate.snap(keys[lower].time) == at ? keys[lower] : nil
        while lower < keys.count && rate.snap(keys[lower].time) == at { lower += 1 }
        next = lower < keys.count && rate.snap(keys[lower].time) <= end ? keys[lower] : nil
    }
}
