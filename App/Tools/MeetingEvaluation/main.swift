import Foundation

struct Turn {
    let range: Range<Int>
    let speaker: String
}

struct Meeting {
    let id: String
    let samples: [Float]
    let turns: [Turn]
}

// Find the most favorable one-to-one mapping between anonymous labels and reference speakers.
// With at most four reference speakers we need only 16 possible sets of matched speakers.
func bestMatch(_ counts: [Int: [String: Int]]) -> Int {
    let speakers = Set(counts.values.flatMap { $0.keys }).sorted()
    var best = [0: 0]
    for label in counts.values {
        let previous = best
        for (used, score) in previous {
            for (i, speaker) in speakers.enumerated() {
                let bit = 1 << i
                guard used & bit == 0, let count = label[speaker] else { continue }
                best[used | bit] = max(best[used | bit, default: 0], score + count)
            }
        }
    }
    return best.values.max() ?? 0
}

typealias Observation = (reading: SpeakerReading, speaker: Int?)

struct Score {
    var solo = 0, measured = 0, labeled = 0, matched = 0, majority = 0
    var overlap = 0, overlapLabeled = 0, labeledClips = 0
    var clipped = 0, samples = 0

    mutating func measure(_ meeting: Meeting, ms: Int, gain: Float) -> ([Observation], [String?]) {
        let edges = Set(meeting.turns.flatMap { [$0.range.lowerBound, $0.range.upperBound] }).sorted()
        var observations: [Observation] = []
        var references: [String?] = []
        for (start, end) in zip(edges, edges.dropFirst()) {
            let active = Set(meeting.turns.filter { $0.range.contains(start) }.map(\.speaker))
            let length = end - start
            guard !active.isEmpty, length >= 5760 else { continue }
            let parts = max(1, Int((Double(length) / Double(ms * 48)).rounded(.toNearestOrEven)))
            for i in 0..<parts {
                let lo = start + length * i / parts
                let hi = start + length * (i + 1) / parts
                let pcm = meeting.samples[lo..<hi].map { sample in
                    let value = sample * gain
                    if abs(value) > 1 { clipped += 1 }
                    return min(1, max(-1, value))
                }
                samples += pcm.count
                if active.count == 1 { solo += 1 } else { overlap += 1 }
                guard let reading = SpeakerReading.measure(pcm[...]) else { continue }
                if active.count == 1 { measured += 1 }
                observations.append((reading, nil))
                references.append(active.count == 1 ? active.first : nil)
            }
        }
        return (observations, references)
    }

    mutating func evaluate(_ meeting: Meeting, ms: Int, gain: Float) {
        let (observations, references) = measure(meeting, ms: ms, gain: gain)
        let labels = SpeakerReading.labels(observations, reserved: [])
        precondition(labels.count == references.count)
        var counts: [Int: [String: Int]] = [:]
        var totals: [String: Int] = [:]
        for (label, reference) in zip(labels, references) {
            guard let label else { continue }
            guard let speaker = reference else { overlapLabeled += 1; continue }
            labeled += 1
            counts[label, default: [:]][speaker, default: 0] += 1
            totals[speaker, default: 0] += 1
        }
        if !counts.isEmpty { labeledClips += 1 }
        matched += bestMatch(counts)
        majority += totals.values.max() ?? 0
    }

    var summary: String {
        "\(solo) \(measured) \(labeled) \(matched) \(majority) \(overlap) \(overlapLabeled) \(labeledClips) \(clipped)/\(samples)"
    }
}

struct CorrectionScore {
    var solo = 0, correct = 0, wrong = 0, anonymous = 0
    var overlap = 0, overlapLabeled = 0

    #if RESCAN
    var guardGuesses = false
    #endif

    mutating func evaluate(_ observations: [Observation], references: [String?], limit: Int, starts: Int,
                           rotateEachVoice: Bool = false) {
        let voices = Set(references.compactMap { $0 }).sorted()
        guard voices.count >= 2 else { return }
        // Leave the low numbers free for newly assigned anonymous speakers.
        let ids = Dictionary(uniqueKeysWithValues: voices.enumerated().map { ($1, 20 + $0) })
        let truth = references.map { $0.flatMap { ids[$0] } }
        for start in 0..<starts {
            var words = observations
            var counts: [Int: Int] = [:]
            if rotateEachVoice {
                for id in ids.values {
                    let examples = truth.indices.filter { truth[$0] == id }
                    words[examples[start % examples.count]].speaker = id
                    counts[id] = 1
                }
            } else {
                for j in words.indices {
                    let i = (j + start * words.count / starts) % words.count
                    guard let id = truth[i], counts[id, default: 0] < limit else { continue }
                    words[i].speaker = id
                    counts[id, default: 0] += 1
                }
            }
            #if RESCAN
            // Scan a shorter cut, then reveal the rest of the same recording.
            // Only new assignments count. Supplied corrections and the first
            // scan's guesses must both remain unchanged on the second pass.
            let end = words.count * 3 / 5
            let cut = Array(words.prefix(end))
            let reserved = Set(words.dropFirst(end).compactMap(\.speaker)).subtracting(cut.compactMap(\.speaker))
            let first = SpeakerReading.labels(cut, reserved: reserved)
            var inferred = Set<Int>()
            for i in first.indices where words[i].speaker == nil && first[i] != nil {
                words[i].speaker = first[i]
                inferred.insert(i)
            }
            let baseline = SpeakerReading.labels(words, reserved: [])
            let labels = guardGuesses ? SpeakerReading.labels(words, reserved: [], inferred: inferred) : baseline
            precondition(labels.indices.allSatisfy { labels[$0] == nil || labels[$0] == baseline[$0] })
            #else
            let labels = SpeakerReading.labels(words, reserved: [])
            #endif
            precondition(labels.count == words.count)
            for i in words.indices {
                if let seed = words[i].speaker {
                    precondition(labels[i] == seed, "Changed a supplied correction")
                    continue
                }
                guard let speaker = truth[i] else {
                    overlap += 1
                    if labels[i] != nil { overlapLabeled += 1 }
                    continue
                }
                solo += 1
                guard let label = labels[i] else { continue }
                if label == speaker { correct += 1 }
                else if counts[label] != nil { wrong += 1 }
                else { anonymous += 1 }
            }
        }
    }
}

func evaluateCorrections(_ meetings: [Meeting], starts: Int) {
    #if RESCAN
    var scores = (0..<8).map { CorrectionScore(guardGuesses: $0 % 2 == 1) }
    let limits = scores.indices.map { $0 / 2 }
    #else
    var scores = [CorrectionScore](repeating: CorrectionScore(), count: 3)
    let limits = [1, 2, 3]
    #endif
    for ms in [320, 200, 500] {
        for meeting in meetings {
            var score = Score()
            let (words, references) = score.measure(meeting, ms: ms, gain: 1)
            for i in scores.indices {
                scores[i].evaluate(words, references: references, limit: limits[i], starts: starts)
            }
        }
    }
    #if RESCAN
    print("mode", terminator: " ")
    #endif
    print("starts maxExamples measuredSolo correct wrong anonymous measuredOverlap overlapLabeled")
    for (i, score) in scores.enumerated() {
        #if RESCAN
        print(score.guardGuesses ? "guarded" : "baseline", terminator: " ")
        #endif
        print(starts, limits[i], score.solo, score.correct, score.wrong, score.anonymous, score.overlap, score.overlapLabeled)
    }
}

/// Shift the segmentation independently of speaker changes. Group only
/// measured windows touching annotated speech. A handoff and simultaneous
/// voices both count as ambiguous, so neither can provide an example.
func evaluateBoundaries(_ meetings: [Meeting]) {
    let development = Set((0..<6).map { "trn0\($0)" })
    let sets = [meetings.filter { development.contains($0.id) },
                meetings.filter { !development.contains($0.id) }]
    let speakers = sets.map { Set($0.flatMap { $0.turns.map(\.speaker) }) }
    precondition(speakers[0].isDisjoint(with: speakers[1]))
    print("split solo correct wrong anonymous multiple multipleLabeled")
    for (index, subset) in sets.enumerated() {
        var score = CorrectionScore()
        for meeting in subset {
            for ms in [170, 200, 260, 320, 410, 500] {
                let width = ms * 48
                for shift in [0, 17, 43, 79] {
                    var observations: [Observation] = []
                    var references: [String?] = []
                    for start in stride(from: width * shift / 100, through: meeting.samples.count - width, by: width) {
                        let window = start..<(start + width)
                        let active = Set(meeting.turns.filter { $0.range.overlaps(window) }.map(\.speaker))
                        guard !active.isEmpty, let reading = SpeakerReading.measure(meeting.samples[window]) else { continue }
                        observations.append((reading, nil))
                        references.append(active.count == 1 ? active.first : nil)
                    }
                    score.evaluate(observations, references: references, limit: 1, starts: 8, rotateEachVoice: true)
                }
            }
        }
        print(index == 0 ? "development" : "validation", score.solo, score.correct, score.wrong,
              score.anonymous, score.overlap, score.overlapLabeled)
    }
}

var turns: [String: [Turn]] = [:]
for split in ["development", "test", "train"] {
    let rttm = try String(contentsOfFile: "debug.\(split).rttm", encoding: .utf8)
    for line in rttm.split(separator: "\n") {
        let fields = line.split(separator: " ")
        let start = Int((Double(fields[3])! * 48_000).rounded())
        let length = Int((Double(fields[4])! * 48_000).rounded())
        let turn = Turn(range: start..<(start + length), speaker: String(fields[7]))
        turns[String(fields[1]), default: []].append(turn)
    }
}
let meetings = try turns.keys.sorted().map { id in
    let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("\(id).pcm")
    let data = try Data(contentsOf: url)
    precondition(data.count >= (turns[id]!.map(\.range.upperBound).max() ?? 0) * MemoryLayout<Float>.size)
    let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    return Meeting(id: id, samples: samples, turns: turns[id]!)
}

#if FIXED
evaluateFixedWindows(meetings)
#else
if ProcessInfo.processInfo.environment["BOUNDARY"] == "1" {
    evaluateBoundaries(meetings)
    exit(0)
}
print("Turn-based estimates only. No word timestamps. Samples outside ±1 are clipped.")
#if RESCAN
let correctionMode: String? = ProcessInfo.processInfo.environment["CORRECTIONS"] ?? "1"
#else
let correctionMode = ProcessInfo.processInfo.environment["CORRECTIONS"]
#endif
if let option = correctionMode {
    guard let starts = Int(option), [1, 12].contains(starts) else {
        FileHandle.standardError.write(Data("Use CORRECTIONS=1 or CORRECTIONS=12\n".utf8))
        exit(2)
    }
    evaluateCorrections(meetings, starts: starts)
    exit(0)
}
print("clip ms gain solo measured labeled matched majority overlap overlapLabeled labeledClips clipped/samples")
let probes: [(Int, Float)] = [(320, 1), (200, 1), (500, 1), (320, 4), (320, 0.25), (320, 0.0625)]
for (ms, gain) in probes {
    var total = Score()
    for meeting in meetings {
        var score = Score()
        score.evaluate(meeting, ms: ms, gain: gain)
        print(meeting.id, ms, gain, score.summary)
        total.solo += score.solo
        total.measured += score.measured
        total.labeled += score.labeled
        total.matched += score.matched
        total.majority += score.majority
        total.overlap += score.overlap
        total.overlapLabeled += score.overlapLabeled
        total.labeledClips += score.labeledClips
        total.clipped += score.clipped
        total.samples += score.samples
    }
    print("total", ms, gain, total.summary)
}
#endif
