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

    mutating func record(_ value: Double, at time: Time) {
        let frame = rate.snap(time)
        if let last = points.last {
            guard frame >= last.time else { return }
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
