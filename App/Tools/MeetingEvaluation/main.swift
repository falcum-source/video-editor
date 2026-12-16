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

struct Score {
    var solo = 0, measured = 0, labeled = 0, matched = 0, majority = 0
    var overlap = 0, overlapLabeled = 0, labeledClips = 0
    var clipped = 0, samples = 0

    mutating func evaluate(_ meeting: Meeting, ms: Int, gain: Float) {
        let edges = Set(meeting.turns.flatMap { [$0.range.lowerBound, $0.range.upperBound] }).sorted()
        var observations: [(reading: SpeakerReading, speaker: Int?)] = []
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

print("Turn-based estimates only. No word timestamps. Samples outside ±1 are clipped.")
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
