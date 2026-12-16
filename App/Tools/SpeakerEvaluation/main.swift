import Foundation

// Same sixfold polyphase interpolation as the original evaluation. A 121-tap sinc
// with a Kaiser window (beta 5), centered on sample zero with zero padding.
private let taps: [Float] = {
    func i0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0
        for n in 1...20 {
            term *= x * x / (4 * Double(n * n))
            sum += term
        }
        return sum
    }
    let kernel = (-60...60).map { k -> Double in
        let angle = Double.pi * Double(k) / 6
        let window = i0(5 * sqrt(1 - pow(Double(k) / 60, 2))) / i0(5)
        return window * (k == 0 ? 1 : sin(angle) / angle)
    }
    let scale = kernel.reduce(0, +)
    return kernel.map { Float($0 / scale) * 6 }
}()

// Only the pinned dataset's uncompressed, mono, 8 kHz, 16-bit WAV layout.
private func load(_ file: URL) throws -> [Float] {
    let bytes = try Data(contentsOf: file)
    let header = Array("RIFF".utf8)
    let format = Array("WAVEfmt ".utf8) + [16,0,0,0, 1,0, 1,0, 64,31,0,0, 128,62,0,0, 2,0, 16,0] + Array("data".utf8)
    guard bytes.count > 44, bytes.count.isMultiple(of: 2), bytes.starts(with: header),
          bytes[8..<40].elementsEqual(format),
          bytes.withUnsafeBytes({ Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))) }) == bytes.count - 44
    else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: file.path]) }

    var output = [Float](repeating: 0, count: (bytes.count - 44) * 3)
    for i in stride(from: 44, to: bytes.count, by: 2) {
        let sample = Float(Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8)) / 32768
        let first = (i - 44) * 3 - 60
        for j in max(0, first)..<min(output.count, first + taps.count) {
            output[j] += sample * taps[j - first]
        }
    }
    return output
}

private func mix(_ a: [Float], _ b: [Float], gain: Float) -> [Float] {
    let n = min(a.count, b.count)
    func normalized(_ signal: [Float]) -> [Float] {
        let start = (signal.count - n) / 2
        let crop = signal[start..<(start + n)]
        let rms = sqrt(crop.reduce(0.0) { $0 + Double($1 * $1) } / Double(n))
        return crop.map { $0 / Float(max(rms, 1e-12)) }
    }
    let samples = zip(normalized(a), normalized(b)).map { ($0 + gain * $1) * 0.08 }
    let scale = samples.reduce(Float(1)) { max($0, abs($1)) }
    return samples.map { $0 / scale }
}

private struct Window {
    let speaker: Int // 0 or 1 for clean speech, 2 for overlapping voices
    let reading: SpeakerReading?

    init(_ samples: [Float], _ speaker: Int) {
        self.speaker = speaker
        reading = SpeakerReading.measure(samples[...]).flatMap { SpeakerReading.dominant([$0]) }
    }
}

#if MICROPHONES
private let directRMS = ProcessInfo.processInfo.environment["MIC_LEVEL"] == "low" ? 0.002 : 0.04

#if STEREO_TEST
// run.sh repeats the same windows for both routes at each bleed level.
private let bleedPercent = CommandLine.arguments[3] == "20" ? 20 : 6
private let downmix = CommandLine.arguments[4] == "downmix"
#else
private let bleedPercent = 6
private let downmix = false
#endif

private extension Window {
    // One direct source per input. The quiet test puts an independent voice on the second mic.
    init(_ a: [Float], _ b: [Float], speaker: Int, file: UUID, gain: Float = 1) {
        let n = min(a.count, b.count)
        func signal(_ samples: [Float]) -> [Float] {
            let start = (samples.count - n) / 2
            let crop = samples[start..<(start + n)]
            let rms = sqrt(crop.reduce(0.0) { $0 + Double($1 * $1) } / Double(n))
            return crop.map { $0 * Float(directRMS / max(rms, 1e-12)) }
        }
        let x = speaker == 1 ? [Float](repeating: 0, count: n) : signal(a)
        #if QUIET_OVERLAP
        let bleedGain: Float = 0
        let secondGain: Float = speaker == 2 ? gain * 0.06 : gain
        #else
        let bleedGain = Float(bleedPercent) / 100
        let secondGain = gain
        #endif
        let y = speaker == 0 ? [Float](repeating: 0, count: n) : signal(b).map { $0 * secondGain }
        var capture = SpeakerCapture()
        var mono = [Float](repeating: 0, count: downmix ? n : 0)
        for (stream, direct, bleed) in [(0, x, y), (1, y, x)] {
            let pcm = (0..<n).map { i in
                max(-1, min(1, direct[i] + (i >= 240 ? bleed[i - 240] * bleedGain : 0)))
            }
            if downmix {
                for i in pcm.indices { mono[i] += 0.5 * pcm[i] }
            } else {
                capture.add(pcm[...], stream: stream, complete: true)
            }
        }
        self.speaker = speaker
        if downmix {
            reading = SpeakerReading.measure(mono[...])
        } else {
            #if STEREO_TEST
            // Match SplitStereo.reading. An active side alone cannot start a pitch group.
            var split = capture.resolve(mediaID: file, microphoneCount: 2)
            split?.requiresIndependentMic = true
            reading = split
            #else
            reading = capture.resolve(mediaID: file, microphoneCount: 2)
            #endif
        }
    }
}
#endif

private struct Rate {
    var hits = 0, total = 0

    mutating func record(_ count: Int, of n: Int = 1) {
        hits += count
        total += n
    }

    var text: String {
        guard total > 0 else { return "n/a" }
        let percent = String(format: "%.1f", 100 * Double(hits) / Double(total))
        return "\(hits)/\(total) (\(percent)%)"
    }
}

private enum Trial { case solo, clean, equal, unequal }

private struct Results {
    var separation = Rate(), purity = Rate(), coverage = Rate(), measured = Rate()
    var equal = Rate(), unequal = Rate(), splits = Rate()

    mutating func score(_ windows: [Window], _ trial: Trial) {
        let voiced = windows.filter { $0.reading != nil }
        let labels = SpeakerReading.labels(voiced.map { ($0.reading!, nil) }, reserved: [])
        precondition(labels.count == voiced.count)
        var counts: [Int: [Int]] = [:]
        var overlaps = 0
        for (window, label) in zip(voiced, labels) {
            guard let label else { continue }
            if window.speaker == 2 { overlaps += 1 }
            else { counts[label, default: [0, 0]][window.speaker] += 1 }
        }
        switch trial {
        case .solo:
            splits.record(counts.count > 1 ? 1 : 0)
        case .clean:
            let separated = counts.values.contains { $0[0] > $0[1] } && counts.values.contains { $0[1] > $0[0] }
            separation.record(separated ? 1 : 0)
            let labeled = counts.values.reduce(0) { $0 + $1[0] + $1[1] }
            purity.record(counts.values.reduce(0) { $0 + max($1[0], $1[1]) }, of: labeled)
            coverage.record(labeled, of: windows.count)
            measured.record(voiced.count, of: windows.count)
        case .equal:
            equal.record(overlaps, of: windows.filter { $0.speaker == 2 }.count)
        case .unequal:
            unequal.record(overlaps, of: windows.filter { $0.speaker == 2 }.count)
        }
    }

    func report(_ split: String) {
        #if QUIET_OVERLAP
        let levels = ("6%", "3% or 12%")
        #else
        let levels = ("equal", "unequal")
        #endif
        print(split, "all separated", separation.text, "purity", purity.text, "coverage", coverage.text,
              "measured", measured.text, levels.0, equal.text, levels.1, unequal.text, "solo splits", splits.text)
    }
}

private func evaluate(_ directory: URL, names: [String], offset: Int) throws -> Results {
    var results = Results()
    for fold in 0..<5 {
        var words: [[[Float]]] = []
        for name in names {
            let samples = try (0..<50).map { i in
                let take = offset + fold * 5 + i / 10
                let file = directory.appendingPathComponent("\((i * 7) % 10)_\(name)_\(take).wav")
                return try load(file)
            }
            #if MICROPHONES
            let source = UUID()
            results.score(samples.map { Window($0, $0, speaker: 0, file: source) }, .solo)
            #else
            results.score(samples.map { Window($0, 0) }, .solo)
            #endif
            words.append(samples)
        }
        for (left, right) in [(0, 1), (0, 2), (1, 2)] {
            let a = words[left]
            // Rotate by three so the two voices never say the same digit in a mixture.
            let b = Array(words[right].dropFirst(3) + words[right].prefix(3))
            #if MICROPHONES
            let file = UUID()
            let first = a.map { Window($0, $0, speaker: 0, file: file) }
            let second = b.map { Window($0, $0, speaker: 1, file: file) }
            #else
            let first = a.map { Window($0, 0) }, second = b.map { Window($0, 1) }
            #endif
            for trial in [Trial.clean, .equal, .unequal] {
                var windows: [Window] = []
                for start in stride(from: 0, to: 50, by: 5) {
                    let turn = start..<(start + 5)
                    windows += first[turn]
                    windows += second[turn]
                    if trial == .clean { continue }
                    for j in turn {
                        let gain: Float = trial == .equal ? 1 : (j.isMultiple(of: 2) ? 0.5 : 2)
                        #if MICROPHONES
                        windows.append(Window(a[j], b[j], speaker: 2, file: file, gain: gain))
                        #else
                        windows.append(Window(mix(a[j], b[j], gain: gain), 2))
                        #endif
                    }
                }
                results.score(windows, trial)
            }
        }
    }
    return results
}

#if QUIET_OVERLAP
print("Separate microphones, independent second voice at 3%, 6% or 12% RMS during overlap, no bleed")
#elseif STEREO_TEST
print("Simulated stereo,", downmix ? "mono downmix," : "split channels,", "\(bleedPercent)% bleed delayed by 5 ms")
#elseif MICROPHONES
print("Simulated two microphones, 6% bleed delayed by 5 ms, one fixed input per person")
#endif
#if MICROPHONES
print("Direct RMS", directRMS)
#endif
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let mode = CommandLine.arguments[2]
do {
    let first = ["george", "jackson", "lucas"], second = ["nicolas", "theo", "yweweler"]
    var batches: [(String, [String], Int)] = []
    if mode != "held" { batches.append(("dev", first, 0)) }
    if mode != "dev" { batches.append(("held", second, 25)) }
    #if QUIET_OVERLAP
    // Use the remaining takes only for the final comparison, never during development.
    if mode == "all" { batches += [("extraA", first, 25), ("extraB", second, 0)] }
    var errors = Rate()
    #endif
    for (label, names, offset) in batches {
        let result = try evaluate(directory, names: names, offset: offset)
        result.report(label)
        #if QUIET_OVERLAP
        errors.record(result.equal.hits + result.unequal.hits, of: result.equal.total + result.unequal.total)
        #endif
    }
    #if QUIET_OVERLAP
    print("Quiet overlaps assigned a speaker", errors.text)
    #endif
} catch {
    FileHandle.standardError.write(Data("Could not read the FSDD recordings: \(error)\n".utf8))
    exit(1)
}
