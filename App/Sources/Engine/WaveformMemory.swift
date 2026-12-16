import EditorCore

/// Decoded peak pyramids kept between timeline paints. A 48 kHz stream uses
/// about 2.7 MB per hour, and every requested mix has its own pyramid. The
/// cache owns the lock and inserts on its utility queue. A hit touches only
/// one dictionary entry, never the sample arrays.
struct WaveformMemory<Key: Hashable> {
    private struct Entry {
        let wave: Waveform
        let bytes: Int
        var used: UInt64
    }

    private let limit: Int
    private var entries: [Key: Entry] = [:]
    private var clock: UInt64 = 0
    private(set) var bytes = 0

    init(limit: Int) { self.limit = limit }

    mutating func get(_ key: Key) -> Waveform? {
        guard let wave = entries[key]?.wave else { return nil }
        clock &+= 1
        entries[key]?.used = clock
        return wave
    }

    mutating func keep(_ wave: Waveform, for key: Key) {
        bytes -= entries.removeValue(forKey: key)?.bytes ?? 0
        let cost = wave.levels.reduce(0) { $0 + $1.low.capacity + $1.high.capacity }
        guard cost <= limit else { return }
        // Also bound metadata for hundreds of very short sound effects.
        while bytes + cost > limit || entries.count >= 512 {
            guard let oldest = entries.min(by: { $0.value.used < $1.value.used }) else { break }
            entries.removeValue(forKey: oldest.key)
            bytes -= oldest.value.bytes
        }
        clock &+= 1
        entries[key] = Entry(wave: wave, bytes: cost, used: clock)
        bytes += cost
    }

    mutating func removeAll() {
        entries.removeAll()
        bytes = 0
    }
}
