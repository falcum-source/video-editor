import EditorCore
import Foundation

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

    // Prepare all the rectangles alongside the peak lookup on the worker. Core Graphics
    // can fill the whole strip at once, including a one-point line through silence.
    func bars(_ sound: Waveform, in range: TimeRange) -> [CGRect] {
        guard !waveform.isEmpty else { return [] }
        let count = Int(ceil(waveform.width))
        let reverse = range.end < range.start
        let source = reverse ? TimeRange(start: range.end, end: range.start) : range
        let samples = sound.peaks(in: source, count: count)
        let half = waveform.height / 2
        let mid = waveform.midY
        return (0..<count).map { column in
            let sample = reverse ? count - 1 - column : column
            let top = mid - half * CGFloat(samples.high[sample])
            let bottom = mid - half * CGFloat(samples.low[sample])
            return CGRect(x: CGFloat(column), y: top, width: 1, height: max(1, bottom - top))
        }
    }
}
