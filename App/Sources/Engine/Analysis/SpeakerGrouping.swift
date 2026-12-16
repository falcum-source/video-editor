import Foundation

/// Only valid inside a single source. Track numbers have no identity across files.
struct SpeakerMicrophone: Hashable, Sendable {
    let mediaID: UUID
    let stream: Int
}

/// Local, anonymous grouping for transcript words. No voiceprint is saved. The estimates are deliberately
/// sparse: unvoiced consonants, unstable pitch, mixed microphones and isolated readings are left alone.
struct SpeakerReading: Sendable {
    let pitch: Double // semitones above 100 Hz
    let brightness: Double // high/low spectral balance in dB
    let level: Double
    var microphone: SpeakerMicrophone? = nil
    var sourceID: UUID? = nil
    // Quiet readings may support independent microphones, never pitch-only grouping.
    var requiresIndependentMic = false

    private var recording: UUID? { sourceID ?? microphone?.mediaID }

    /// A word at 48 kHz. Average six samples at a time for the 8 kHz correlation search.
    static func measure(_ pcm: ArraySlice<Float>, quietMic: Bool = false) -> SpeakerReading? {
        guard pcm.count >= 5_760 else { return nil }
        var pitches: [Double] = [], balances: [Double] = []
        var energy = 0.0, voicedEnergy = 0.0, frames = 0
        var x = [Double](repeating: 0, count: 320)
        let floor = quietMic ? SpeechOverlap.quietMicMeanSquare * Double(x.count) : 0.003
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
            guard power.isFinite, power > floor, high > 0 else { continue }
            if let peak = pitchPeak(x) {
                // Quiet gaps and consonants should carry less weight than a strong vowel.
                voicedEnergy += power * peak.strength
                pitches.append(12 * log2(80 / Double(peak.lag)))
                balances.append(10 * log10(high / power))
            }
        }
        guard pitches.count >= 3, voicedEnergy >= 0.8 * energy, energy.isFinite else { return nil }
        pitches.sort()
        balances.sort()
        let n = pitches.count
        guard pitches[3*n/4] - pitches[n/4] < 3, !SpeechOverlap.likely(pcm, quietMic: quietMic) else { return nil }
        return SpeakerReading(pitch: pitches[n/2], brightness: balances[n/2],
                              level: 10 * log10(energy / Double(frames * x.count)), requiresIndependentMic: quietMic)
    }

    /// Compare four candidate periods at once, preserving the order of
    /// additions for each correlation and the first convincing peak across
    /// lane boundaries. A later multiple would suggest a lower voice.
    static func pitchPeak(_ x: [Double]) -> (lag: Int, strength: Double)? {
        guard x.count == 320 else { return nil }
        var last = 0.0, previous = 0.0
        // The padded search 21...112 fits exactly (207 + 112 == 319).
        // Only 22...110 contributes to the peak decision.
        for base in stride(from: 21, through: 109, by: 4) {
            var cross = SIMD4<Double>.zero, norm = SIMD4<Double>.zero
            for i in 0..<208 {
                let j = i + base
                let a = SIMD4<Double>(repeating: x[i])
                let b = SIMD4(x[j], x[j + 1], x[j + 2], x[j + 3])
                cross += a * b
                norm += a * a + b * b
            }
            for lane in 0..<4 {
                let lag = base + lane
                guard (22...110).contains(lag) else { continue }
                let match = 2 * cross[lane] / max(1e-12, norm[lane])
                if last > 0.78, last > previous, last >= match { return (lag - 1, last) }
                previous = last
                last = match
            }
        }
        return nil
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

    /// Existing assignments always survive a rescan. A label without local
    /// confirmation may veto a conflict but cannot by itself justify a new
    /// label. Keep the same observations and withhold just those speaker numbers.
    static func labels(_ words: [(reading: Self, speaker: Int?)], reserved: Set<Int>,
                       inferred: Set<Int>) -> [Int?] {
        var result = labels(words, reserved: reserved)
        guard !inferred.isEmpty, !Task.isCancelled,
              words.indices.contains(where: { words[$0].speaker == nil && result[$0] != nil }) else { return result }
        var independent = words
        for i in inferred where independent.indices.contains(i) { independent[i].speaker = nil }
        let checked = labels(independent, reserved: reserved)
        for i in words.indices where words[i].speaker == nil && result[i] != checked[i] {
            result[i] = nil
        }
        return result
    }

    /// Find peaks in the whole recording first. Changes in intonation and vowel brightness can
    /// fragment one person's speech into several small groups if we assign words as they arrive.
    static func labels(_ words: [(reading: Self, speaker: Int?)], reserved: Set<Int>) -> [Int?] {
        guard let first = words.first else { return [] }
        guard words.dropFirst().contains(where: { $0.reading.recording != first.reading.recording }) else {
            return recordingLabels(words, reserved: reserved)
        }

        // Even when microphones lack enough evidence, similar voices in two files
        // must never pool their measurements or inherit one another's corrections.
        let groups = Dictionary(grouping: words.indices) { words[$0].reading.recording }
        var result = words.map(\.speaker)
        var owners: [Int: Int] = [:]
        for indices in groups.values {
            for id in Set(indices.compactMap { result[$0] }) { owners[id, default: 0] += 1 }
        }
        let assigned = Set(owners.keys)
        for indices in groups.values {
            if Task.isCancelled { return words.map(\.speaker) }
            let local = indices.compactMap { result[$0] }.filter { owners[$0] == 1 }
            let protected = reserved.union(assigned.subtracting(local))
            let labels = recordingLabels(indices.map { words[$0] }, reserved: protected)
            for (index, label) in zip(indices, labels) { result[index] = label }
        }

        // Local anonymous numbers may collide. Allocate in observation order
        // across files, preserving all manual numbers, including shared ones.
        var available = (0..<64).filter { !reserved.contains($0) && !assigned.contains($0) }.makeIterator()
        var numbers: [UUID?: [Int: Int]] = [:]
        for i in words.indices {
            guard let label = result[i], !assigned.contains(label) else { continue }
            let source = words[i].reading.recording
            if let number = numbers[source]?[label] {
                result[i] = number
            } else {
                let number = available.next()
                numbers[source, default: [:]][label] = number
                result[i] = number
            }
        }
        return result
    }

    static let minimumMicWords = 3

    private static func recordingLabels(_ words: [(reading: Self, speaker: Int?)], reserved: Set<Int>) -> [Int?] {
        // A microphone is evidence only within one recording. Require repeated, clean
        // observations from two inputs before using it instead of a pitch estimate.
        var byMic: [SpeakerMicrophone: [Int]] = [:]
        for (index, word) in words.enumerated() {
            if let mic = word.reading.microphone { byMic[mic, default: []].append(index) }
        }
        let supported = byMic.filter { $0.value.count >= minimumMicWords }
        let sources = Dictionary(grouping: supported.keys, by: \.mediaID)
        let independent = Set(sources.filter { $0.value.count >= 2 }.keys)
        // A brief reply may not reach the minimum for grouping by mic.
        // Pitch cannot extend the only corrected mic's names to another
        // mic. When multiple mics have distinct corrections, a pitch match
        // also cannot override that local evidence on a corrected mic.
        func checked(_ labels: [Int?]) -> [Int?] {
            guard independent.isEmpty, byMic.count > 1 else { return labels }
            var corrections: [SpeakerMicrophone: Set<Int>] = [:]
            var known = Set<Int>()
            for word in words {
                guard let id = word.speaker else { continue }
                guard let mic = word.reading.microphone else { return labels }
                corrections[mic, default: []].insert(id)
                known.insert(id)
            }
            guard !known.isEmpty else { return labels }
            let single = corrections.count == 1
            if !single {
                // A shared name or a shared mic is not an exclusive route.
                guard corrections.count == known.count,
                      corrections.values.allSatisfy({ $0.count == 1 }) else { return labels }
            }
            var result = labels
            for (mic, indices) in byMic {
                guard single || corrections[mic] != nil else { continue }
                for i in indices where words[i].speaker == nil {
                    guard let id = labels[i], known.contains(id), corrections[mic]?.contains(id) != true else { continue }
                    result[i] = nil
                }
            }
            return result
        }
        if independent.isEmpty && !words.contains(where: { $0.reading.requiresIndependentMic }) {
            return checked(acousticLabels(words, reserved: reserved, singleMix: byMic.isEmpty))
        }
        var result = words.map(\.speaker)
        let anchors = Dictionary(grouping: result.compactMap { $0 }, by: { $0 })
        var used = reserved.union(anchors.keys)
        var covered = Set<Int>()
        for (mic, indices) in byMic.sorted(by: { $0.value[0] < $1.value[0] }) where independent.contains(mic.mediaID) {
            covered.formUnion(indices)
            guard indices.count >= minimumMicWords else { continue }
            let corrections = indices.compactMap { result[$0] }
            let distinct = Set(corrections)
            guard distinct.count <= 1,
                  let id = corrections.first ?? (0..<64).first(where: { !used.contains($0) }),
                  (0..<64).contains(id), !reserved.contains(id),
                  corrections.count == (anchors[id]?.count ?? 0) else { continue }
            // One mic may have changed hands. Never flatten distinct recurring voices.
            let evidence = acousticLabels(indices.map { (words[$0].reading, nil) }, reserved: [])
            guard Set(evidence.compactMap { $0 }).count <= 1 else { continue }
            for i in indices { result[i] = id }
            used.insert(id)
        }
        // Unconfirmed quiet inputs cannot seed pitch groups or carry a
        // correction into another group. Their manual numbers stay reserved.
        for i in words.indices where words[i].reading.requiresIndependentMic { covered.insert(i) }
        let remaining = words.indices.filter { !covered.contains($0) }
        let protected = reserved.union(covered.compactMap { result[$0] })
        let rest = acousticLabels(remaining.map { words[$0] }, reserved: protected)
        for (i, label) in zip(remaining, rest) { result[i] = label }
        return checked(result)
    }

    private static func acousticLabels(_ words: [(reading: Self, speaker: Int?)], reserved: Set<Int>,
                                       singleMix: Bool = false) -> [Int?] {
        var out = words.map(\.speaker)
        // When two corrected voices share a pitch, use spectral balance only when
        // repeated examples are tight, separate and consistent. Never seed a new ID.
        // Skip this refinement on heavily labelled transcripts instead of ignoring
        // contradictions beyond an arbitrary prefix of the examples.
        let closePitch = 1.5
        let labelled = words.indices.filter { out[$0] != nil }
        if (6...256).contains(labelled.count) {
            let examples = Dictionary(grouping: labelled, by: { out[$0]! })
            for i in words.indices where out[i] == nil {
                if i.isMultiple(of: 128), Task.isCancelled { return out }
                let reading = words[i].reading
                var nearby = 0
                var candidate: Int?
                var ambiguous = false
                for (id, references) in examples {
                    var close = 0, nearest = Double.infinity, furthest = 0.0
                    for index in references {
                        let sample = words[index].reading
                        guard abs(sample.pitch - reading.pitch) < closePitch else { continue }
                        close += 1
                        let distance = abs(sample.brightness - reading.brightness)
                        nearest = min(nearest, distance)
                        furthest = max(furthest, distance)
                    }
                    if close >= 3 { nearby += 1 }
                    if close >= 3, furthest <= 2, candidate == nil {
                        candidate = id
                    } else if nearest < 6 {
                        ambiguous = true
                        break
                    }
                }
                if nearby >= 2, !ambiguous, let id = candidate, !reserved.contains(id),
                   (0..<64).contains(id) { out[i] = id }
            }
        }
        var assignedCounts: [Int: Int] = [:]
        for case let id? in out { assignedCounts[id, default: 0] += 1 }
        var used = reserved.union(assignedCounts.keys)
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
            var isolated: (pitch: Double, turn: ClosedRange<Int>)?
            // Even a single correction outside this group makes reusing its number unsafe.
            if !group.anchors.isEmpty {
                let matches = group.indices.filter { words[$0].speaker == id }
                guard matches.count == assignedCounts[id] else { continue }
                // A competing correction can fall just outside the peak's two-semitone
                // window. Require repeated support before extending a number across
                // similar voices, even when the competitor never forms its own peak.
                if matches.count < 3, labelled.contains(where: {
                    words[$0].speaker != id && abs(words[$0].reading.pitch - group.pitch) < separation
                }) { continue }
                // Require a close pitch match beyond a speaker change when a
                // lone example sits between two different voices. At either
                // end of the corrections, a single mixed recording provides no
                // independent mic to disambiguate the far side of a change.
                if matches.count == 1, let index = matches.first {
                    let before = labelled.last(where: { $0 < index })
                    let after = labelled.first(where: { $0 > index })
                    let needsCloseMatch: Bool
                    if let before, let after {
                        needsCloseMatch = words[before].speaker != words[after].speaker
                    } else {
                        needsCloseMatch = singleMix && labelled.count > 1
                    }
                    if needsCloseMatch {
                        isolated = (words[index].reading.pitch, (before ?? 0)...(after ?? words.count - 1))
                    }
                }
            }
            used.insert(id)
            for i in group.indices where out[i] == nil {
                if let isolated, !isolated.turn.contains(i),
                   abs(words[i].reading.pitch - isolated.pitch) >= closePitch { continue }
                out[i] = id
            }
        }
        return out
    }
}
