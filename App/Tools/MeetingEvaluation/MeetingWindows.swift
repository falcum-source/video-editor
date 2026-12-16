#if FIXED
import Foundation

/// Score real speech on a fixed clock. The reference is not used to cut, discard,
/// order or label observations. It is used separately to construct the mic stress test.
private struct Window {
    let samples: ArraySlice<Float>
    let turns: [Turn]
    let reading: SpeakerReading?

    var speakers: Set<String> { Set(turns.map(\.speaker)) }
    var simultaneous: Bool {
        turns.contains { a in
            turns.contains { b in a.speaker != b.speaker && a.range.overlaps(b.range) }
        }
    }
    var fullSolo: String? {
        guard speakers.count == 1 else { return nil }
        return turns.first { $0.range.lowerBound <= samples.startIndex && $0.range.upperBound >= samples.endIndex }?.speaker
    }
}

private struct Count {
    var trials = 0, accepted = 0
    mutating func add(_ success: Bool) {
        trials += 1
        if success { accepted += 1 }
    }
    var result: String { "\(accepted)/\(trials)" }
}

private struct Windows {
    var solo = Count(), overlap = Count(), handoff = Count(), silence = Count()
    var soloReadings = 0, overlapReadings = 0, matched = 0, majority = 0
    var clean = Count(), delay = Count()

    mutating func merge(_ row: Windows) {
        for key in [\Windows.solo, \.overlap, \.handoff, \.silence, \.clean, \.delay] {
            self[keyPath: key].trials += row[keyPath: key].trials
            self[keyPath: key].accepted += row[keyPath: key].accepted
        }
        soloReadings += row.soloReadings
        overlapReadings += row.overlapReadings
        matched += row.matched
        majority += row.majority
    }

    mutating func measure(_ meeting: Meeting, ms: Int, candidates: inout [Candidate]) {
        let size = ms * 48
        let windows = stride(from: 0, through: meeting.samples.count - size, by: size).map { start in
            let samples = meeting.samples[start..<(start + size)]
            return Window(samples: samples, turns: meeting.turns.filter { $0.range.overlaps(samples.indices) },
                          reading: SpeakerReading.measure(samples))
        }
        let words: [Observation] = windows.compactMap { $0.reading.map { ($0, nil) } }
        var labels = SpeakerReading.labels(words, reserved: []).makeIterator()
        var counts: [Int: [String: Int]] = [:]
        var totals: [String: Int] = [:]
        for window in windows {
            let label: Int? = window.reading == nil ? nil : labels.next()!
            let speakers = window.speakers
            if speakers.isEmpty { silence.add(label != nil) }
            else if speakers.count == 1, let speaker = speakers.first {
                solo.add(label != nil)
                if window.reading != nil { soloReadings += 1 }
                if let label {
                    counts[label, default: [:]][speaker, default: 0] += 1
                    totals[speaker, default: 0] += 1
                }
            } else if window.simultaneous {
                overlap.add(label != nil)
                if window.reading != nil { overlapReadings += 1 }
            } else { handoff.add(label != nil) }
        }
        matched += bestMatch(counts)
        majority += totals.values.max() ?? 0

        // Probe isolated speech and a delayed copy even if no pitch was found.
        let silence = [Float](repeating: 0, count: size)
        for window in windows {
            guard let speaker = window.fullSolo else { continue }
            let lead = Candidate(window: window, meeting: meeting.id, speaker: speaker)
            clean.add(lead.accepted(silence))
            let lag = 20 * 48
            let delayed = [Float](repeating: 0, count: lag) + window.samples.dropLast(lag).map { $0 * level }
            delay.add(lead.accepted(delayed))
            if window.reading != nil { candidates.append(lead) }
        }
    }

    var summary: String {
        "\(solo.result) \(soloReadings) \(matched) \(majority) \(overlap.result) \(overlapReadings) \(handoff.result) \(silence.result) " +
        "\(clean.result) \(delay.result)"
    }
}

private let level = Float(pow(10.0, -24.0 / 20))

/// A simulated second microphone uses a nonadjacent recording excerpt. Its
/// identity is only used to construct the pair and never sent to the detector.
private struct Candidate {
    let window: Window
    let meeting: String
    let speaker: String

    func accepted(_ other: [Float]) -> Bool {
        let media = UUID()
        var pair = SpeakerCapture()
        pair.add(window.samples, stream: 0, complete: true)
        pair.add(other[...], stream: 1, complete: true)
        let reading = pair.resolve(mediaID: media, microphoneCount: 2)
        precondition(reading == nil || reading?.microphone == SpeakerMicrophone(mediaID: media, stream: 0))
        return reading != nil
    }

    var power: Float { window.samples.reduce(0) { $0 + $1 * $1 } }

    func accepted(with partner: Candidate) -> Bool {
        let scale = level * sqrt(power / partner.power)
        return accepted(partner.window.samples.map { $0 * scale })
    }
}

private enum PairKind: String, CaseIterable {
    case different, similarPitch, sameSpeaker

    func test(_ leads: [Candidate]) -> Count {
        var score = Count(), used = Set<Int>()
        for (i, a) in leads.enumerated() where !used.contains(i) {
            for j in (i + 1)..<leads.count where !used.contains(j) {
                let b = leads[j]
                if self == .sameSpeaker {
                    guard a.meeting == b.meeting, a.speaker == b.speaker,
                          b.window.samples.startIndex - a.window.samples.startIndex >= 2 * a.window.samples.count else { continue }
                } else {
                    guard a.meeting != b.meeting, a.speaker != b.speaker else { continue }
                    if self == .similarPitch {
                        guard let x = a.window.reading, let y = b.window.reading, abs(x.pitch - y.pitch) <= 2 else { continue }
                    }
                }
                used.insert(j)
                score.add(a.accepted(with: b))
                score.add(b.accepted(with: a))
                break
            }
        }
        return score
    }
}

func evaluateFixedWindows(_ meetings: [Meeting]) {
    print("Real mono labels/trials through silence. Simulated paired mic readings/trials from clean onward.")
    print("clip ms solo soloReadings matched majority overlap overlapReadings handoff silence clean delay20ms")
    for ms in [320, 200, 500] {
        var total = Windows(), candidates: [Candidate] = []
        for meeting in meetings {
            var row = Windows()
            row.measure(meeting, ms: ms, candidates: &candidates)
            print(meeting.id, ms, row.summary)
            total.merge(row)
        }
        print("total", ms, total.summary)
        for kind in PairKind.allCases {
            print("pair", ms, kind.rawValue, kind.test(candidates).result)
        }
    }
}
#endif
