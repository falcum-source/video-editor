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
        var energy = 0.0, voicedEnergy = 0.0, frames = 0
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
                    // Quiet gaps and consonants should carry less weight than a strong vowel.
                    voicedEnergy += power * last
                    pitches.append(12 * log2(80 / Double(lag - 1)))
                    balances.append(10 * log10(high / power))
                    break
                }
                previous = last
                last = match
            }
        }
        guard pitches.count >= 3, voicedEnergy >= 0.8 * energy, energy.isFinite else { return nil }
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

    /// Smooth over nearby notes. The lag search covers -6 ... 23 semitones. Leave two
    /// bins on each side so the lowest and highest voices get the same weighting.
    private static func pitchPeaks(_ pitches: [Double]) -> [Int] {
        let notes = -6...23
        let offset = 2 - notes.lowerBound
        var support = [Int](repeating: 0, count: notes.count + 4)
        for pitch in pitches where (-6...23).contains(pitch) {
            let bin = Int(pitch.rounded()) + offset
            for delta in -2...2 { support[bin + delta] += 3 - abs(delta) }
        }
        return notes.filter { note in
            let bin = note + offset
            return support[bin] >= 6 && support[bin] > support[bin - 1] && support[bin] >= support[bin + 1]
        }
    }

    /// Find peaks in the whole recording first. Changes in intonation and vowel brightness can
    /// fragment one person's speech into several small groups if we assign words as they arrive.
    static func labels(_ words: [(reading: Self, speaker: Int?)], reserved: Set<Int>) -> [Int?] {
        var out = words.map(\.speaker)
        let assigned = out.compactMap { $0 }
        var used = reserved.union(assigned)
        let peaks = pitchPeaks(words.map { $0.reading.pitch })

        struct Group {
            let indices: [Int]
            let anchors: Set<Int>
            let note: Int
            let pitch: Double
            let spread: Double
        }
        var groups: [Group] = []
        for note in peaks {
            let near = words.indices.filter {
                abs(words[$0].reading.pitch - Double(note)) <= 2 && words[$0].reading.brightness.isFinite
            }
            guard near.count >= 3 else { continue }
            let pitch = near.reduce(0.0) { $0 + words[$1].reading.pitch } / Double(near.count)
            let balances = near.map { words[$0].reading.brightness }.sorted()
            let brightness = balances[balances.count / 2]
            let indices = near.filter {
                let r = words[$0].reading
                return abs(pitch - r.pitch) < 1.75 && abs(brightness - r.brightness) < 5
            }
            guard indices.count >= 3 else { continue }
            let anchors = Set(near.compactMap { words[$0].speaker })
            let spread = indices.reduce(0.0) { max($0, abs(words[$1].reading.pitch - pitch)) }
            groups.append(Group(indices: indices, anchors: anchors, note: note, pitch: pitch, spread: spread))
        }
        // A gradual pitch sweep can have a peak at each end with no actual speaker change.
        if groups.count > 1, !zip(words, words.dropFirst()).contains(where: {
            abs($0.reading.pitch - $1.reading.pitch) >= 3
        }) { return out }
        let largest = groups.map { $0.indices.count }.max() ?? 0
        let separation = 4.25
        let stable = groups.filter { group in
            // Occasional emphasis can form a small second peak. Look for a sustained turn
            // or repeated evidence before creating another anonymous speaker.
            let count = group.indices.count
            let nearby = groups.contains {
                $0.note != group.note && abs($0.pitch - group.pitch) < separation + $0.spread + group.spread
            }
            if group.anchors.isEmpty, count * 10 < largest || (count == 3 && nearby) {
                guard (2..<count).contains(where: { group.indices[$0] - group.indices[$0 - 2] == 2 }) else {
                    return false
                }
            }
            return !groups.contains { other in
                other.note != group.note && abs(other.pitch - group.pitch) < separation
                    && other.indices.count * 2 >= count
            }
        }
        // Scattered readings can produce accidental peaks, even in a long recording.
        guard stable.reduce(0, { $0 + $1.indices.count }) * 4 >= words.count else { return out }
        // A broad single peak could be a mixture of similar voices.
        if stable.count == 1, let group = stable.first, group.anchors.isEmpty,
           group.indices.count * 10 < words.count * 9 { return out }
        // Keep numbering in first-appearance order. Conflicting corrections only label their own words.
        for group in stable.sorted(by: { $0.indices[0] < $1.indices[0] }) {
            guard group.anchors.count <= 1,
                  let id = group.anchors.first ?? (0..<64).first(where: { !used.contains($0) }),
                  !reserved.contains(id), (0..<64).contains(id) else { continue }
            // Even a single correction outside this group makes reusing its number unsafe.
            if !group.anchors.isEmpty {
                let matching = group.indices.filter { words[$0].speaker == id }.count
                guard matching == assigned.filter({ $0 == id }).count else { continue }
            }
            used.insert(id)
            for i in group.indices where out[i] == nil { out[i] = id }
        }
        return out
    }
}
