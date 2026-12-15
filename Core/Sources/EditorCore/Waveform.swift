import Foundation

/// The shape of a sound for drawing it on the timeline: the lowest and the highest sample of every short stretch,
/// and the same again for stretches twice, four times, eight times… as long. Whatever the zoom, drawing reads about
/// as many values as there are columns on screen, never the sound itself.
public struct Waveform: Hashable, Sendable {
    /// One zoom level. `low` and `high` hold one value per stretch of `samplesPerPeak` samples, as −127…127.
    public struct Level: Hashable, Sendable {
        public var samplesPerPeak: Int
        public var low: [Int8]
        public var high: [Int8]
    }

    public let sampleRate: Double
    /// How many samples (per channel) the sound has.
    public let sampleCount: Int
    /// The finest level first; each next one covers twice as many samples per value.
    public let levels: [Level]

    public var duration: Time { sampleRate > 0 ? Time(seconds: Double(sampleCount) / sampleRate) : .zero }
    public var isEmpty: Bool { sampleCount == 0 }

    /// The sound between two times as `count` columns: the lowest and highest value of each, −1…1. Columns outside
    /// the sound are silent.
    public func peaks(in range: TimeRange, count: Int) -> (low: [Float], high: [Float]) {
        var low = [Float](repeating: 0, count: max(0, count)), high = low
        guard count > 0, sampleCount > 0, range.duration > .zero, let finest = levels.first else { return (low, high) }
        let first = range.start.seconds * sampleRate
        let perColumn = range.duration.seconds * sampleRate / Double(count)
        // The coarsest level that still has at least one value per column.
        var level = finest
        for candidate in levels where Double(candidate.samplesPerPeak) <= perColumn { level = candidate }
        let per = Double(level.samplesPerPeak)
        for column in 0..<count {
            let from = first + Double(column) * perColumn, to = from + perColumn
            guard to > 0, from < Double(sampleCount) else { continue }
            let a = max(0, Int((from / per).rounded(.down)))
            let b = min(level.low.count, max(a + 1, Int((to / per).rounded(.up))))
            guard a < b else { continue }
            var lowest = Int8.max, highest = Int8.min
            for i in a..<b {
                lowest = min(lowest, level.low[i])
                highest = max(highest, level.high[i])
            }
            low[column] = Float(lowest) / 127
            high[column] = Float(highest) / 127
        }
        return (low, high)
    }

    // MARK: Saving

    private static let magic: [UInt8] = [0x57, 0x56, 0x46, 0x31]   // "WVF1"

    /// A compact form to keep on disk (making a waveform means reading the whole sound).
    public func encoded() -> Data {
        var data = Data(Waveform.magic)
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        put(sampleRate.bitPattern)
        put(UInt64(sampleCount))
        put(UInt32(levels.count))
        for level in levels {
            put(UInt32(level.samplesPerPeak))
            put(UInt32(level.low.count))
            level.low.withUnsafeBytes { data.append(contentsOf: $0) }
            level.high.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        return data
    }

    /// nil when the data isn't a waveform saved by `encoded()` (it is then simply made again).
    public init?(encoded data: Data) {
        let bytes = [UInt8](data)
        var at = 0
        func take<T: FixedWidthInteger>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard at + size <= bytes.count else { return nil }
            var value: T = 0
            for i in 0..<size { value |= T(truncatingIfNeeded: bytes[at + i]) << T(truncatingIfNeeded: 8 * i) }
            at += size
            return value
        }
        guard bytes.count >= 4, Array(bytes[0..<4]) == Waveform.magic else { return nil }
        at = 4
        guard let rate = take(UInt64.self), let samples = take(UInt64.self), let count = take(UInt32.self),
              count <= 64, samples <= UInt64(Int32.max) * 64 else { return nil }
        var levels: [Level] = []
        for _ in 0..<count {
            guard let per = take(UInt32.self), per > 0, let n = take(UInt32.self),
                  at + 2 * Int(n) <= bytes.count else { return nil }
            let low = bytes[at..<at + Int(n)].map { Int8(bitPattern: $0) }
            let high = bytes[at + Int(n)..<at + 2 * Int(n)].map { Int8(bitPattern: $0) }
            at += 2 * Int(n)
            levels.append(Level(samplesPerPeak: Int(per), low: low, high: high))
        }
        let sampleRate = Double(bitPattern: rate)
        guard sampleRate.isFinite, sampleRate >= 0 else { return nil }
        self.sampleRate = sampleRate
        sampleCount = Int(samples)
        self.levels = levels
    }

    init(sampleRate: Double, sampleCount: Int, levels: [Level]) {
        self.sampleRate = sampleRate; self.sampleCount = sampleCount; self.levels = levels
    }
}

/// Makes a waveform from a sound fed in pieces, as it is read from the file.
public struct WaveformBuilder: Sendable {
    public let sampleRate: Double
    public let channels: Int
    public let samplesPerPeak: Int

    private var low: [Int8] = []
    private var high: [Int8] = []
    /// The stretch being filled.
    private var currentLow: Float = 0
    private var currentHigh: Float = 0
    private var filled = 0
    private var frames = 0
    /// A sample cut in two by the end of a piece (interleaved sound fed in odd-sized pieces).
    private var carry: [Float] = []

    /// `samplesPerPeak`: how many samples one value of the finest level stands for (256 is about 6 ms at 44.1 kHz).
    public init(sampleRate: Double, channels: Int, samplesPerPeak: Int = 256) {
        self.sampleRate = sampleRate
        self.channels = max(1, channels)
        self.samplesPerPeak = max(1, samplesPerPeak)
    }

    /// The next piece of the sound: samples −1…1, the channels interleaved (L R L R…).
    public mutating func append(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { append($0) }
    }

    public mutating func append(_ samples: UnsafeBufferPointer<Float>) {
        var index = 0
        if !carry.isEmpty {
            while carry.count < channels, index < samples.count { carry.append(samples[index]); index += 1 }
            guard carry.count == channels else { return }
            let frame = carry
            carry.removeAll(keepingCapacity: true)
            frame.withUnsafeBufferPointer { add($0, from: 0) }
        }
        while index + channels <= samples.count {
            add(samples, from: index)
            index += channels
        }
        while index < samples.count { carry.append(samples[index]); index += 1 }
    }

    /// One moment of the sound, all its channels: the waveform shows the widest of them.
    private mutating func add(_ samples: UnsafeBufferPointer<Float>, from index: Int) {
        var lowest = Float.infinity, highest = -Float.infinity
        for c in 0..<channels {
            var value = samples[index + c]
            if !value.isFinite { value = 0 }   // a damaged sample is silence, not a spike
            if value < lowest { lowest = value }
            if value > highest { highest = value }
        }
        if filled == 0 { currentLow = lowest; currentHigh = highest } else {
            if lowest < currentLow { currentLow = lowest }
            if highest > currentHigh { currentHigh = highest }
        }
        filled += 1
        frames += 1
        if filled == samplesPerPeak { flush() }
    }

    private mutating func flush() {
        guard filled > 0 else { return }
        low.append(WaveformBuilder.quantize(currentLow))
        high.append(WaveformBuilder.quantize(currentHigh))
        filled = 0
    }

    static func quantize(_ value: Float) -> Int8 {
        guard value.isFinite else { return 0 }
        return Int8((min(max(value, -1), 1) * 127).rounded())
    }

    /// The waveform of everything fed so far.
    public func finish() -> Waveform {
        var done = self
        done.flush()
        var levels = [Waveform.Level(samplesPerPeak: samplesPerPeak, low: done.low, high: done.high)]
        // Halve until a level is small enough to draw a whole long sound from (a few hundred values).
        while let last = levels.last, last.low.count > 256 {
            let count = (last.low.count + 1) / 2
            var low = [Int8](repeating: 0, count: count), high = low
            for i in 0..<count {
                let a = 2 * i, b = min(2 * i + 1, last.low.count - 1)
                low[i] = min(last.low[a], last.low[b])
                high[i] = max(last.high[a], last.high[b])
            }
            levels.append(Waveform.Level(samplesPerPeak: last.samplesPerPeak * 2, low: low, high: high))
        }
        return Waveform(sampleRate: sampleRate, sampleCount: done.frames, levels: levels)
    }
}
