import Foundation

/// Local, anonymous grouping for transcript words. No voiceprint is saved. The estimates are deliberately
/// sparse: unvoiced consonants, unstable pitch, mixed microphones and isolated readings are left alone.
struct SpeakerReading: Sendable {
    let pitch: Double // semitones above 100 Hz
    let brightness: Double // high/low spectral balance in dB
    let level: Double

    /// A word at 48 kHz. Average six samples at a time for the 8 kHz correlation search.
    static func measure(_ pcm: ArraySlice<Float>) -> SpeakerReading? {
        guard pcm.count >= 5_760 else { return nil }
        var pitches: [Double] = [], balances: [Double] = []
        var energy = 0.0, frames = 0
        var x = [Double](repeating: 0, count: 320)
        for start in stride(from: pcm.startIndex, through: pcm.endIndex - 1920, by: 1440) {
            var mean = 0.0
            for i in x.indices {
                let j = start + i * 6
                var sum = 0.0
                for k in j..<(j + 6) { sum += Double(pcm[k]) }
                x[i] = sum / 6
                mean += x[i]
            }
            mean /= Double(x.count)
            var power = 0.0, high = 0.0
            for i in x.indices {
                x[i] -= mean
                power += x[i] * x[i]
                if i > 0 { high += pow(x[i] - x[i-1], 2) }
            }
            frames += 1
            energy += power
            guard power.isFinite, power > 0.003, high > 0 else { continue }
            // Take the first convincing peak to avoid mistaking a multiple of the period for a lower voice.
            var last = 0.0, previous = 0.0
            for lag in 22...110 {
                var cross = 0.0, norm = 0.0
                for i in 0..<208 {
                    let a = x[i], b = x[i + lag]
                    cross += a * b
                    norm += a * a + b * b
                }
                let match = 2 * cross / max(1e-12, norm)
                if last > 0.78, last > previous, last >= match {
                    pitches.append(12 * log2(80 / Double(lag - 1)))
                    balances.append(10 * log10(high / power))
                    break
                }
                previous = last
                last = match
            }
        }
        guard pitches.count >= 3, pitches.count * 2 >= frames, energy.isFinite else { return nil }
        pitches.sort()
        balances.sort()
        let n = pitches.count
        guard pitches[3*n/4] - pitches[n/4] < 3 else { return nil }
        return SpeakerReading(pitch: pitches[n/2], brightness: balances[n/2],
                              level: 10 * log10(energy / Double(frames * x.count)))
    }

    /// Reject crosstalk: only use a microphone with a clear lead.
    static func dominant(_ readings: [Self]) -> Self? {
        let ranked = readings.sorted { $0.level > $1.level }
        guard let best = ranked.first, ranked.count == 1 || best.level - ranked[1].level > 12 else { return nil }
        return best
    }

    /// Repeated, well-separated groups only. A manually assigned ID anchors a group, but conflicting
    /// assignments make the entire group ambiguous. Never attribute a new word to a named person.
    static func labels(_ words: [(reading: Self, speaker: Int?)], reserved: Set<Int>) -> [Int?] {
        struct Group {
            var pitch: Double
            var brightness: Double
            var indices: [Int]
        }
        var groups: [Group] = []
        for (index, word) in words.enumerated() {
            let r = word.reading
            let near = groups.indices.filter {
                abs(groups[$0].pitch - r.pitch) <= 2 && abs(groups[$0].brightness - r.brightness) <= 5
            }
            if near.count == 1, let k = near.first {
                groups[k].indices.append(index)
                let n = Double(groups[k].indices.count)
                groups[k].pitch += (r.pitch - groups[k].pitch) / n
                groups[k].brightness += (r.brightness - groups[k].brightness) / n
            } else if near.isEmpty, groups.count < 64 {
                groups.append(Group(pitch: r.pitch, brightness: r.brightness, indices: [index]))
            }
        }
        var out = words.map(\.speaker)
        var used = reserved.union(out.compactMap { $0 })
        let stable = groups.filter { $0.indices.count >= 3 }
        for (k, group) in stable.enumerated() {
            guard !stable.indices.contains(where: {
                $0 != k && abs(stable[$0].pitch - group.pitch) < 5
            }) else { continue }
            let existing = Set(group.indices.compactMap { words[$0].speaker })
            guard existing.count <= 1, let id = existing.first ?? (0..<64).first(where: { !used.contains($0) }),
                  !reserved.contains(id), (0..<64).contains(id) else { continue }
            used.insert(id)
            for i in group.indices where out[i] == nil {
                let r = words[i].reading
                if abs(group.pitch - r.pitch) < 2 && abs(group.brightness - r.brightness) < 5 { out[i] = id }
            }
        }
        return out
    }
}
