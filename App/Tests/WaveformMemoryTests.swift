import EditorCore
import XCTest
@testable import Editor

final class WaveformMemoryTests: XCTestCase {
    private func wave(_ length: Int, value: Float = 0.25) -> Waveform {
        var builder = WaveformBuilder(sampleRate: 48_000, channels: 1, samplesPerPeak: 1)
        builder.append([Float](repeating: value, count: length))
        return builder.finish()
    }

    func testRepeatedPansKeepHotStreamAndBoundAllLevelsIncludingMixes() throws {
        let a = wave(4096), b = wave(4096, value: 0.75)
        let mix = try XCTUnwrap(Waveform.combined([a, b]))
        func cost(_ wave: Waveform) -> Int {
            wave.levels.reduce(0) { $0 + $1.low.capacity + $1.high.capacity }
        }
        let limit = cost(a) + max(cost(b), cost(mix))
        var store = WaveformMemory<Int>(limit: limit)
        store.keep(a, for: 0)
        store.keep(b, for: 1)
        XCTAssertEqual(store.bytes, cost(a) + cost(b))
        for _ in 0..<100 { XCTAssertNotNil(store.get(0)) }
        store.keep(mix, for: -1)
        XCTAssertEqual(store.get(-1), mix)
        XCTAssertEqual(store.get(0), a)
        XCTAssertNil(store.get(1))
        XCTAssertEqual(store.bytes, cost(a) + cost(mix))
        store.keep(mix, for: -1)
        XCTAssertEqual(store.bytes, cost(a) + cost(mix))
        store.keep(wave(65_536), for: 2)
        XCTAssertNil(store.get(2))
        XCTAssertLessThanOrEqual(store.bytes, limit)
        store.removeAll()
        XCTAssertNil(store.get(-1))
        XCTAssertEqual(store.bytes, 0)
    }
}
