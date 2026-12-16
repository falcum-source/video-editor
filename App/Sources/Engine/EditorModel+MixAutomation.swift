import EditorCore
import Foundation

extension EditorModel {
    /// One undo step per pass, including a single point entered while paused.
    @discardableResult
    func writeMixAutomation(_ points: [(time: Time, value: Double)], parameter: MixAutomationParameter,
                            strip: MixStrip) -> Bool {
        guard !isDragging else { return false }
        return edit(parameter == .volume ? "Automate volume" : "Automate pan") {
            try $0.setMixAutomation(points, parameter: parameter, strip: strip)
        }
    }

    /// Clearing restores the strip's static setting. Removing a single key preserves the rest of the pass.
    @discardableResult
    func removeMixAutomation(_ parameter: MixAutomationParameter, strip: MixStrip, at time: Time? = nil) -> Bool {
        guard !isDragging else { return false }
        return edit(time == nil ? "Clear automation" : "Remove mix keyframe") { project in
            let keys = project.mixAutomation(parameter, of: strip)
            var remaining: [(time: Time, value: Double)] = []
            if let time {
                let frame = project.settings.frameRate.snap(time)
                remaining = keys.filter { $0.time != frame }.map { ($0.time, $0.value) }
                guard remaining.count < keys.count else { return }
            }
            try project.clearMixAutomation(parameter: parameter, strip: strip)
            if !remaining.isEmpty {
                try project.setMixAutomation(remaining, parameter: parameter, strip: strip)
            }
        }
    }
}

/// Collect touches locally so playback keeps its composition during the pass. Preserve the end of
/// each stationary hold and limit samples to one per frame before the core simplifies the curve.
struct MixerPass {
    let rate: FrameRate
    private(set) var points: [(time: Time, value: Double)] = []

    private(set) var looped = false

    init(rate: FrameRate) { self.rate = rate }

    mutating func record(_ value: Double, at time: Time) {
        guard !looped, value.isFinite else { return }
        let frame = rate.snap(time)
        if let last = points.last {
            // A new lap can catch up to the old time. Never splice it onto the first pass.
            guard frame >= last.time else {
                looped = true
                return
            }
            if frame == last.time {
                points[points.count - 1].value = value
                return
            }
            // Slider events stop while a finger holds still. Keep the plateau up to the next movement.
            if last.value != value, frame - last.time > rate.frame + rate.frame {
                record(last.value, at: frame - rate.frame)
            }
            if last.value == value, points.count > 1, points[points.count - 2].value == value {
                points.removeLast()
            }
        }
        points.append((frame, value))
    }
}

/// A fader pass is local until release or playback stop. Either event can arrive first.
/// Losing the selected fader or cancelling the touch discards the pending points.
struct MixerTouch {
    private(set) var pass: MixerPass?

    private var target: (strip: MixStrip, parameter: MixAutomationParameter)?

    private var monitoring: (bus: MixerMonitor, token: UUID)?

    mutating func begin(rate: FrameRate, strip: MixStrip, parameter: MixAutomationParameter, monitor: MixerMonitor? = nil) {
        guard pass == nil else { return }
        target = (strip, parameter)
        pass = MixerPass(rate: rate)
        if let monitor { monitoring = (monitor, monitor.begin()) }
    }

    mutating func record(_ value: Double, at time: Time) {
        guard let target, value.isFinite else { return }
        pass?.record(value, at: time)
        if pass?.looped == true { stopMonitoring(); return }
        if let monitoring {
            monitoring.bus.set(value, strip: target.strip, parameter: target.parameter, token: monitoring.token)
        }
    }

    private mutating func stopMonitoring() {
        if let monitoring { monitoring.bus.end(monitoring.token) }
        monitoring = nil
    }

    mutating func cancel() {
        stopMonitoring()
        pass = nil
        target = nil
    }

    mutating func finish(at time: Time, strip: MixStrip, parameter: MixAutomationParameter)
        -> [(time: Time, value: Double)]? {
        guard var completed = pass, let target else { return nil }
        cancel()
        guard target.strip == strip, target.parameter == parameter else { return nil }
        guard let last = completed.points.last else { return nil }
        completed.record(last.value, at: time)
        return completed.points
    }
}
