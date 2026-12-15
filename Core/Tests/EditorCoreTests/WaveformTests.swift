import XCTest
@testable import EditorCore

final class WaveformTests: XCTestCase {
    func sine(seconds: Double, rate: Double = 44100, frequency: Double = 440, amplitude: Float = 0.5) -> [Float] {
        (0..<Int(seconds * rate)).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / rate)) }
    }

    func testEmpty() {
        let w = WaveformBuilder(sampleRate: 44100, channels: 2).finish()
        XCTAssertTrue(w.isEmpty)
        XCTAssertEqual(w.duration, .zero)
        let peaks = w.peaks(in: TimeRange(start: .zero, duration: s(1)), count: 10)
        XCTAssertEqual(peaks.low, [Float](repeating: 0, count: 10))
        XCTAssertEqual(w.peaks(in: TimeRange(start: .zero, duration: s(1)), count: 0).high, [])
    }

    func testSineFillsItsAmplitude() {
        var b = WaveformBuilder(sampleRate: 44100, channels: 1)
        b.append(sine(seconds: 2))
        let w = b.finish()
        XCTAssertEqual(w.sampleCount, 88200)
        XCTAssertEqual(w.duration.seconds, 2, accuracy: 0.0001)
        XCTAssertEqual(w.levels[0].low.count, (88200 + 255) / 256)
        for (a, b) in zip(w.levels, w.levels.dropFirst()) {
            XCTAssertEqual(b.samplesPerPeak, a.samplesPerPeak * 2)
            XCTAssertEqual(b.low.count, (a.low.count + 1) / 2)
        }
        XCTAssertLessThanOrEqual(w.levels.last!.low.count, 256)
        for count in [1, 7, 100, 1000, 5000] {
            let peaks = w.peaks(in: TimeRange(start: .zero, duration: s(2)), count: count)
            XCTAssertEqual(peaks.high.count, count)
            for (low, high) in zip(peaks.low, peaks.high) {
                XCTAssertEqual(high, 0.5, accuracy: 0.02, "count \(count)")
                XCTAssertEqual(low, -0.5, accuracy: 0.02, "count \(count)")
            }
        }
    }

    func testFeedingInPiecesGivesTheSame() {
        let stereo = zip(sine(seconds: 1.3), sine(seconds: 1.3, frequency: 97, amplitude: 0.9)).flatMap { [$0, $1] }
        var whole = WaveformBuilder(sampleRate: 44100, channels: 2)
        whole.append(stereo)
        // Odd-sized pieces cut a left/right pair in two: the builder has to carry the half over.
        for size in [1, 3, 255, 1001, 4096] {
            var pieces = WaveformBuilder(sampleRate: 44100, channels: 2)
            var at = 0
            while at < stereo.count {
                pieces.append(Array(stereo[at..<min(stereo.count, at + size)]))
                at += size
            }
            XCTAssertEqual(pieces.finish(), whole.finish(), "pieces of \(size)")
        }
        // Two channels: the wider one shows.
        let peaks = whole.finish().peaks(in: TimeRange(start: .zero, duration: s(1.3)), count: 20)
        XCTAssertEqual(peaks.high.max()!, 0.9, accuracy: 0.02)
    }

    func testAClickLandsInItsColumnAtEveryZoom() {
        var samples = [Float](repeating: 0, count: 44100 * 10)
        samples[44100 * 7 + 100] = 1          // a click at 7 s
        samples[44100 * 7 + 101] = -1
        var b = WaveformBuilder(sampleRate: 44100, channels: 1)
        b.append(samples)
        let w = b.finish()
        for count in [10, 100, 1000, 10000] {
            let peaks = w.peaks(in: TimeRange(start: .zero, duration: s(10)), count: count)
            let loud = peaks.high.indices.filter { peaks.high[$0] > 0.5 }
            let expected = Int(7.0023 / 10 * Double(count))
            XCTAssertFalse(loud.isEmpty, "count \(count)")
            // Zoomed in past the finest level, one value (256 samples) is several columns wide.
            let slack = 2 + Int(256 / (441000 / Double(count)))
            for column in loud { XCTAssertLessThanOrEqual(abs(column - expected), slack, "count \(count)") }
            XCTAssertEqual(peaks.low[loud[0]], -1, accuracy: 0.01)
        }
        // Zoomed in on a stretch that doesn't hold the click: silence.
        let quiet = w.peaks(in: TimeRange(start: s(2), duration: s(3)), count: 500)
        XCTAssertEqual(quiet.high.max(), 0)
        // A range reaching past both ends: silent outside the sound, the click still in place.
        let wide = w.peaks(in: TimeRange(start: s(-10), duration: s(30)), count: 30)
        XCTAssertEqual(wide.high[0...9].max(), 0)
        XCTAssertEqual(wide.high[20...29].max(), 0)
        XCTAssertGreaterThan(wide.high[17], 0.5)
    }

    func testClippingAndBadSamples() {
        var b = WaveformBuilder(sampleRate: 8000, channels: 1, samplesPerPeak: 4)
        b.append([2, -3, .nan, .infinity, 0.25, 0.25, 0.25])
        let w = b.finish()
        XCTAssertEqual(w.levels[0].high, [127, 32])
        XCTAssertEqual(w.levels[0].low, [-127, 32])
        XCTAssertEqual(w.sampleCount, 7)
    }

    func testSaveAndLoad() {
        var b = WaveformBuilder(sampleRate: 48000, channels: 1)
        b.append(sine(seconds: 3, rate: 48000))
        let w = b.finish()
        let data = w.encoded()
        XCTAssertEqual(Waveform(encoded: data), w)
        XCTAssertLessThan(data.count, 3 * 48000 / 256 * 2 * 2 + 200)
        XCTAssertNil(Waveform(encoded: Data()))
        XCTAssertNil(Waveform(encoded: Data([1, 2, 3, 4, 5, 6, 7, 8])))
        XCTAssertNil(Waveform(encoded: data.prefix(data.count - 1)))
        XCTAssertNil(Waveform(encoded: data.prefix(20)))
        let empty = WaveformBuilder(sampleRate: 44100, channels: 1).finish()
        XCTAssertEqual(Waveform(encoded: empty.encoded()), empty)
    }
}
