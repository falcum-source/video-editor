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

    private func pulse(at time: Time) -> Waveform {
        var samples = [Float](repeating: 0, count: 48_000 * 10)
        samples[Int((time.seconds * 48_000).rounded())] = 1
        var builder = WaveformBuilder(sampleRate: 48_000, channels: 1, samplesPerPeak: 16)
        builder.append(samples)
        return builder.finish()
    }

    func testTrimmedSpeedChangesKeepSeparateAndMixedMicrophonePeaksAligned() throws {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 10), duration: Time(seconds: 8))
        clip.sourceStart = Time(seconds: 2)
        clip.speedRamp = [SpeedKey(time: .zero, speed: 0.5, easing: .hold),
                          SpeedKey(time: Time(seconds: 4), speed: 1.5)]
        let scale = TimelineScale(rate: .ntsc30, duration: clip.end, pointsPerSecond: 72)
        for reversed in [false, true] {
            clip.reversed = reversed
            let a = clip.sourceTime(at: clip.start + Time(seconds: 3))
            let b = clip.sourceTime(at: clip.start + Time(seconds: 6))
            let mic1 = pulse(at: a), mic2 = pulse(at: b)
            let mix = try XCTUnwrap(Waveform.combined([mic1, mic2]))
            for trim: CGFloat in [0, 91] {
                let left = scale.x(clip.start) + trim, right = scale.x(clip.end) - trim
                let layout = TimelineClipDrawing(size: CGSize(width: right - left, height: 66),
                                                 audioOnly: true, hasSound: true)
                let slice = TimelineMediaSlice(clip: clip, left: left, right: right, scale: scale)
                var spans = 0
                slice.spans(columns: Int(right - left)) { _, _ in spans += 1 }
                XCTAssertEqual(spans, 2, "Each held speed should need only one peak query")
                let x = 216 - Int(trim), y = 432 - Int(trim)
                func hits(_ sound: Waveform) -> Set<Int> {
                    Set(layout.bars(sound, in: slice).filter { $0.height > 10 }.map { Int($0.minX) })
                }
                let first = hits(mic1), second = hits(mic2)
                XCTAssertFalse(first.isEmpty || second.isEmpty)
                XCTAssertTrue(first.allSatisfy { abs($0 - x) <= 1 })
                XCTAssertTrue(second.allSatisfy { abs($0 - y) <= 1 })
                XCTAssertEqual(hits(mix), first.union(second))
                XCTAssertEqual(slice.sample(x, of: Int(right - left)), a)
                XCTAssertEqual(slice.sample(y, of: Int(right - left)), b)
            }
        }
    }

    func testFractionalWindowAndCurvedRampsCoverTheSameSourceAsPlayback() {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 10), duration: Time(seconds: 8))
        clip.sourceStart = Time(seconds: 2)
        let scale = TimelineScale(rate: .fps24, duration: clip.end, pointsPerSecond: 2048)
        let left = scale.x(clip.start) + 42, right = left + 2048
        let exact = TimelineMediaSlice(clip: clip, left: left, right: right, scale: scale)
        let target = clip.sourceStart + Time(seconds: 0.5)
        XCTAssertEqual(exact.sample(982, of: 2048), target)
        let layout = TimelineClipDrawing(size: CGSize(width: 2048, height: 66), audioOnly: true, hasSound: true)
        let hits = layout.bars(pulse(at: target), in: exact).filter { $0.height > 10 }
        XCTAssertFalse(hits.isEmpty)
        XCTAssertTrue(hits.allSatisfy { abs($0.minX - 982) <= 1 })

        clip.speedRamp = [SpeedKey(time: Time(seconds: -1), speed: 1.5, easing: .hold),
                          SpeedKey(time: Time(seconds: 0.174), speed: 0.5, easing: .easeInOut),
                          SpeedKey(time: Time(seconds: 0.672), speed: 2)]
        for reversed in [false, true] {
            clip.reversed = reversed
            let slice = TimelineMediaSlice(clip: clip, left: left, right: right, scale: scale)
            for count in [1, 7, 129, 2048] {
                var column = 0
                slice.spans(columns: count) { length, range in
                    for i in 0...length {
                        let position = left + CGFloat(column + i) / CGFloat(count) * (right - left)
                        let expected = clip.sourceTime(at: Time(seconds: Double(position / scale.pointsPerSecond)))
                        let sampled = range.start + range.duration.scaled(by: Double(i) / Double(length))
                        XCTAssertLessThanOrEqual(abs((sampled - expected).flicks), 3)
                    }
                    column += length
                }
                XCTAssertEqual(column, count)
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
