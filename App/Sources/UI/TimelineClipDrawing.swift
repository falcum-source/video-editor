import EditorCore
import Foundation

/// Media drawing follows the visible fraction of a clip. Do not snap a
/// scrolling window to edit frames: at high zoom a frame spans many points.
struct TimelineMediaSlice: Sendable {
    let clip: Clip
    let left: CGFloat
    let right: CGFloat
    let scale: TimelineScale

    private func time(_ index: Int, of count: Int) -> Time {
        // Round once, at the requested position. Interpolating between
        // rounded endpoints can slip a thumbnail into the previous bucket.
        let x = left + (right - left) * CGFloat(index) / CGFloat(count)
        return Time(seconds: Double(x / scale.pointsPerSecond)).clamped(clip.start, clip.end)
    }

    func sample(_ index: Int, of count: Int) -> Time {
        clip.sourceTime(at: time(index, of: count))
    }

    /// Group adjacent columns only when the playback rate is constant.
    /// A column straddling a speed key consumes the whole mapped interval.
    func spans(columns: Int, visit: (Int, TimeRange) -> Void) {
        let timeline = TimeRange(start: time(0, of: columns), end: time(columns, of: columns))
        var previous = clip.sourceTime(at: timeline.start)
        guard let keys = clip.speedRamp, !clip.freeze, !timeline.isEmpty else {
            visit(columns, TimeRange(start: previous, end: clip.sourceTime(at: timeline.end)))
            return
        }
        let start = timeline.start - clip.start
        var first = 0, key = 0
        while first < columns {
            if Task.isCancelled { return }
            let local = time(first, of: columns) - clip.start
            while key < keys.count, keys[key].time <= local { key += 1 }
            let end: Int
            if key == keys.count {
                end = columns
            } else if key == 0 || keys[key - 1].easing == .hold || keys[key - 1].speed == keys[key].speed {
                let span = min(timeline.duration, keys[key].time - start)
                end = max(first + 1, Int(span.seconds / timeline.duration.seconds * Double(columns)))
            } else {
                end = first + 1
            }
            let next = sample(end, of: columns)
            visit(end - first, TimeRange(start: previous, end: next))
            previous = next
            first = end
        }
    }
}

/// A mounted slice has a title, optional picture strip and optional waveform.
struct TimelineClipDrawing: Sendable {
    let pictures: CGRect
    let waveform: CGRect
    let tileCount: Int

    init(size: CGSize, audioOnly: Bool, hasSound: Bool) {
        let waveHeight: CGFloat = audioOnly ? max(0, size.height - 18) : (hasSound ? 16 : 0)
        waveform = CGRect(x: 0, y: size.height - waveHeight, width: size.width, height: waveHeight)
        pictures = CGRect(x: 0, y: 18, width: size.width, height: max(0, waveform.minY - 18))
        tileCount = max(1, Int(ceil(size.width / 72)))
    }

    func tiles(_ indices: Range<Int>) -> CGRect {
        let step = pictures.width / CGFloat(tileCount)
        return CGRect(x: CGFloat(indices.lowerBound) * step, y: pictures.minY,
                      width: CGFloat(indices.count) * step, height: pictures.height)
    }

    func visibleTiles(in dirty: CGRect) -> Range<Int> {
        let span = dirty.intersection(pictures)
        guard !span.isEmpty else { return 0..<0 }
        let step = pictures.width / CGFloat(tileCount)
        return (Int(floor(span.minX / step))..<Int(ceil(span.maxX / step))).clamped(to: 0..<tileCount)
    }

    // Shared edges alone can satisfy CGRect.intersects. A picture ends exactly
    // where the waveform starts and shouldn't trigger another waveform fill.
    func needsWaveform(in dirty: CGRect) -> Bool { !dirty.intersection(waveform).isEmpty }

    func bars(_ sound: Waveform, in slice: TimelineMediaSlice) -> [CGRect] {
        guard !waveform.isEmpty else { return [] }
        let count = Int(ceil(waveform.width))
        var result = [CGRect]()
        result.reserveCapacity(count)
        slice.spans(columns: count) { length, range in
            appendBars(sound, in: range, count: length, to: &result)
        }
        return result
    }

    func bars(_ sound: Waveform, in range: TimeRange) -> [CGRect] {
        guard !waveform.isEmpty else { return [] }
        var result = [CGRect]()
        appendBars(sound, in: range, count: Int(ceil(waveform.width)), to: &result)
        return result
    }

    // Prepare all the rectangles alongside the peak lookup on the worker. Core Graphics
    // can fill the whole strip at once, including a one-point line through silence.
    private func appendBars(_ sound: Waveform, in range: TimeRange, count: Int, to result: inout [CGRect]) {
        let reverse = range.end < range.start
        let source = reverse ? TimeRange(start: range.end, end: range.start) : range
        let samples = sound.peaks(in: source, count: count)
        let half = waveform.height / 2
        let mid = waveform.midY
        for column in 0..<count {
            let sample = reverse ? count - 1 - column : column
            let top = mid - half * CGFloat(samples.high[sample])
            let bottom = mid - half * CGFloat(samples.low[sample])
            result.append(CGRect(x: CGFloat(result.count), y: top, width: 1, height: max(1, bottom - top)))
        }
    }
}
