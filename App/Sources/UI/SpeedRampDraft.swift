import EditorCore
import Foundation

/// Edit in the clip's current time coordinates. Applying the whole draft once keeps each key on its picture.
struct SpeedRampDraft {
    let clip: Clip
    let rate: FrameRate
    private(set) var keys: [SpeedKey]
    private(set) var index = 0

    init(clip: Clip, rate: FrameRate) {
        self.clip = clip
        self.rate = rate
        keys = clip.speedRamp ?? []
        if keys.isEmpty {
            keys = [SpeedKey(time: .zero, speed: clip.speed), SpeedKey(time: clip.duration, speed: clip.speed)]
        }
    }

    var point: SpeedKey { keys[index] }
    var curve: Clip {
        var result = clip
        result.speedRamp = keys
        return result
    }

    mutating func select(_ i: Int) {
        if keys.indices.contains(i) { index = i }
    }

    mutating func change(speed: Double) {
        guard speed.isFinite else { return }
        keys[index].speed = min(Project.speedRange.upperBound, max(Project.speedRange.lowerBound, speed))
    }

    mutating func shape(_ easing: Easing) { keys[index].easing = easing }

    mutating func move(to time: Time) {
        let start = index == 0 ? Time.zero : max(.zero, rate.ceil(keys[index - 1].time + rate.frame))
        let end = index + 1 == keys.count ? clip.duration : min(clip.duration, rate.floor(keys[index + 1].time - rate.frame))
        guard start <= end else { return }
        keys[index].time = rate.snap(time).clamped(start, end)
    }

    @discardableResult
    mutating func add(at time: Time) -> Bool {
        let t = rate.snap(time)
        guard t >= .zero, t <= clip.duration else { return false }
        if let i = keys.firstIndex(where: { abs(($0.time - t).flicks) * 2 < rate.frame.flicks }) {
            index = i
            return false
        }
        let speed = curve.speed(atClipTime: t)
        index = keys.firstIndex(where: { $0.time > t }) ?? keys.count
        keys.insert(SpeedKey(time: t, speed: speed), at: index)
        return true
    }

    mutating func remove() {
        guard keys.count > 1 else { return }
        keys.remove(at: index)
        index = min(index, keys.count - 1)
    }
}
