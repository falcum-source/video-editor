import EditorCore
import XCTest
@testable import Editor

final class TimelineClipDrawingTests: XCTestCase {
    func testFractionalTilesAndCoalescedUpdatesCoverEveryDirtyPixel() {
        for width: CGFloat in [1, 39.75, 72, 72.25, 288, 640.5, 1570] {
            let layout = TimelineClipDrawing(size: CGSize(width: width, height: 66), audioOnly: false, hasSound: true)
            XCTAssertEqual(layout.pictures.height, 32)
            XCTAssertEqual(layout.waveform.minY, 50)
            XCTAssertEqual(layout.waveform.maxY, 66)
            XCTAssertTrue(layout.visibleTiles(in: layout.waveform).isEmpty)
            let all = 0..<layout.tileCount
            XCTAssertEqual(layout.visibleTiles(in: layout.pictures.union(layout.waveform)), all)
            XCTAssertTrue(layout.needsWaveform(in: layout.pictures.union(layout.waveform)))
            for first in all {
                for end in (first + 1)...layout.tileCount {
                    let dirty = layout.tiles(first..<end).integral
                    XCTAssertFalse(layout.needsWaveform(in: dirty))
                    let visible = layout.visibleTiles(in: dirty)
                    for i in all {
                        let frame = layout.tiles(i..<(i + 1))
                        if frame.intersection(dirty).width > 0.00001 {
                            XCTAssertTrue(visible.contains(i), "Missing tile \(i) in \(dirty) at width \(width)")
                        }
                    }
                    XCTAssertTrue(visible.contains(first) && visible.contains(end - 1))
                }
            }
        }
    }

    func testForwardAndReversedBarsMatchOriginalSampleGeometry() {
        var builder = WaveformBuilder(sampleRate: 48_000, channels: 2, samplesPerPeak: 1)
        let values = (0..<8192).map { Float(($0 % 113) - 56) / 56 }
        builder.append(values)
        let sound = builder.finish()
        let range = TimeRange(start: Time(seconds: -0.02), end: Time(seconds: 0.12))
        let reverse = TimeRange(start: range.end, end: range.start)
        for width: CGFloat in [1, 80.25, 305, 1570] {
            let count = Int(ceil(width))
            let samples = sound.peaks(in: range, count: count)
            for audio in [false, true] {
                for height: CGFloat in [66, 88] {
                    let layout = TimelineClipDrawing(size: CGSize(width: width, height: height),
                                                     audioOnly: audio, hasSound: true)
                    let forward = layout.bars(sound, in: range)
                    let backward = layout.bars(sound, in: reverse)
                    XCTAssertEqual(forward.count, count)
                    XCTAssertEqual(backward.count, count)
                    let half = (audio ? height - 18 : 16) / 2
                    for column in 0..<count {
                        let top = height - half - half * CGFloat(samples.high[column])
                        let bottom = height - half - half * CGFloat(samples.low[column])
                        let expected = CGRect(x: CGFloat(column), y: top, width: 1, height: max(1, bottom - top))
                        XCTAssertEqual(forward[column], expected)
                        let other = count - 1 - column
                        XCTAssertEqual(backward[other], expected.offsetBy(dx: CGFloat(other - column), dy: 0))
                    }
                }
            }
        }
    }

    func testLongSliceWithSeparatelyDeliveredThumbnailsSkipsWaveformRepaints() {
        let layout = TimelineClipDrawing(size: CGSize(width: 1186 + 384, height: 66), audioOnly: false, hasSound: true)
        XCTAssertEqual(layout.tileCount, 22)
        var pictures = 0
        for i in 0..<layout.tileCount {
            let dirty = layout.tiles(i..<(i + 1)).integral
            let visible = layout.visibleTiles(in: dirty)
            // Model a cold cache returning one more tile at a time.
            pictures += visible.filter { $0 <= i }.count
            XCTAssertFalse(layout.needsWaveform(in: dirty))
        }
        XCTAssertLessThanOrEqual(pictures, layout.tileCount * 2)
        XCTAssertTrue(layout.needsWaveform(in: layout.waveform))
        XCTAssertTrue(layout.visibleTiles(in: layout.waveform).isEmpty)
    }

    func testSilentMovieAndAudioOnlyClipsUseSeparateRegions() {
        let size = CGSize(width: 620.5, height: 88)
        let audio = TimelineClipDrawing(size: size, audioOnly: true, hasSound: true)
        let silent = TimelineClipDrawing(size: size, audioOnly: false, hasSound: false)
        XCTAssertEqual(audio.waveform, silent.pictures)
        XCTAssertTrue(audio.visibleTiles(in: CGRect(origin: .zero, size: size)).isEmpty)
        XCTAssertFalse(silent.needsWaveform(in: CGRect(origin: .zero, size: size)))
    }
}
