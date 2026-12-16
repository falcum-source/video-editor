import Foundation

/// Evidence for one transcript word, collected one stream at a time. Never retain the PCM.
/// A failed pitch estimate does not mean that a competing microphone was silent.
struct SpeakerCapture {
    private struct Input {
        let stream: Int
        let peak: Double
        let power: Double
        let reading: SpeakerReading?
        let complete: Bool
        let envelope: [Double]
        let lowBand: [Float]

        /// Two people can have the same pitch and word envelope. A delayed copy
        /// should also correlate in the lower speech band, even with polarity
        /// reversed. This check can only veto, never rescue a rejected word.
        func unrelated(to other: Input) -> Bool {
            guard !lowBand.isEmpty, lowBand.count == other.lowBand.count else { return false }
            let a = lowBand.reduce(0) { $0 + $1 * $1 }
            let b = other.lowBand.reduce(0) { $0 + $1 * $1 }
            // Ignore broadband hiss (little low-band energy) and steady mains
            // hum (little sample-to-sample variation relative to its energy).
            let count = Float(lowBand.count)
            guard a > 0.12 * Float(power) * count, b > 0.12 * Float(other.power) * count else { return false }
            var change: Float = 0
            for i in 1..<lowBand.count {
                let d = other.lowBand[i] - other.lowBand[i - 1]
                change += d * d
            }
            guard change > 0.05 * b else { return false }
            // Allow the weaker mic to lag by 50 ms or lead by 20 ms.
            // Check the common short delays first at 2.4 kHz.
            let threshold = 0.32 * sqrt(a * b)
            for offset in 0...168 {
                let lag = offset <= 120 ? offset : 120 - offset
                var dot: Float = 0
                for i in max(0, -lag)..<min(lowBand.count, lowBand.count - lag) {
                    dot += lowBand[i] * other.lowBand[i + lag]
                }
                if abs(dot) >= threshold { return false }
            }
            return true
        }

        /// A quieter copy has roughly the same rise and fall even at a different gain.
        /// Compare RMS per block, allowing for small changes from delay and room noise.
        func matchesEnvelope(of other: Input) -> Bool {
            guard !envelope.isEmpty, envelope.count == other.envelope.count else { return true }
            var product = 0.0, a = 0.0, b = 0.0
            for (x, y) in zip(envelope, other.envelope) {
                product += sqrt(x * y)
                a += x
                b += y
            }
            // At very low levels a second voice may be too quiet for a pitch.
            // Require the shape of a delayed copy to agree more closely.
            let agreement = reading?.requiresIndependentMic == true ? 0.98 : 0.90
            return product >= agreement * sqrt(a * b)
        }
    }

    private var inputs: [Input] = []
    private var invalid = false

    /// Only individual microphones can help distinguish similar voices. A game, chat bus or mixed
    /// program may contain many voices even if the recorder calls it "Voice" or writes it in mono.
    static func individualMic(channels: Int, name: String?) -> Bool {
        let label = (name ?? "").lowercased()
        let buses = ["game", "mix", "chat", "party", "discord", "music", "system", "desktop",
                     "program", "output", "master", "comms", "teamspeak", "soundtrack"]
        guard !buses.contains(where: label.contains) else { return false }
        let mics = ["mic", "headset", "lavalier", "boom", "voice", "commentary", "narrat"]
        return channels == 1 || mics.contains(where: label.contains)
    }

    /// Keep a short-time peak as well as mean square power so a brief interjection on a second mic
    /// cannot disappear into the quiet part of a long word. Remove DC in each 20 ms block at 48 kHz.
    mutating func add(_ pcm: ArraySlice<Float>, stream: Int, complete: Bool) {
        guard !pcm.isEmpty else { return }
        var energy = 0.0, peak = 0.0
        // Keep the original 20 ms blocks through two seconds. Pool consecutive
        // blocks for longer words so both mics still have at most 100 values.
        var envelope: [Double] = []
        let blocks = 1 + (pcm.count - 1) / 960
        for start in stride(from: pcm.startIndex, to: pcm.endIndex, by: 960) {
            let end = min(start + 960, pcm.endIndex)
            var sum = 0.0, squares = 0.0
            for i in start..<end {
                let x = Double(pcm[i])
                sum += x
                squares += x * x
            }
            guard squares.isFinite else { invalid = true; return }
            let n = Double(end - start)
            let power = max(0, squares - sum * sum / n)
            energy += power
            let block = power / max(n, 240)
            peak = max(peak, block)
            if complete {
                if blocks <= 100 {
                    envelope.append(block)
                } else {
                    let index = (start - pcm.startIndex) / 960 * 100 / blocks
                    if index == envelope.count { envelope.append(block) }
                    else { envelope[index] += block }
                }
            }
        }
        var reading = complete ? SpeakerReading.measure(pcm) : nil
        let mean = energy / Double(pcm.count)
        // Only retry below −50 dBFS and with at least 2 dB of rise above
        // the word average. A steady hum can otherwise look perfectly voiced.
        if complete, reading == nil, mean < 1e-5, peak > SpeechOverlap.quietMicMeanSquare, peak > 1.6 * mean {
            reading = SpeakerReading.measure(pcm, quietMic: true)
        }
        // At most 4,800 block averages per mic for the current analysis
        // window. These are discarded at resolution and never enter a reading.
        var lowBand: [Float] = []
        if complete, (5_760...96_000).contains(pcm.count), mean > 0 {
            lowBand.reserveCapacity(pcm.count / 20)
            for i in stride(from: pcm.startIndex, through: pcm.endIndex - 20, by: 20) {
                var sum: Float = 0
                for j in i..<(i + 20) { sum += pcm[j] }
                lowBand.append(sum * 0.05)
            }
            let dc = lowBand.reduce(0, +) / Float(lowBand.count)
            for i in lowBand.indices { lowBand[i] -= dc }
        }
        inputs.append(Input(stream: stream, peak: peak, power: mean,
                            reading: reading, complete: complete, envelope: envelope, lowBand: lowBand))
    }

    /// A lead of 18 dB in both measures is required for separate microphones. Even a quieter,
    /// clearly voiced second speaker invalidates the word when pitch or timbre disagree.
    func resolve(mediaID: UUID, microphoneCount: Int?) -> SpeakerReading? {
        guard !invalid, let best = inputs.max(by: { $0.peak < $1.peak }), var reading = best.reading else { return nil }
        let separate = inputs.count > 1 && inputs.count == microphoneCount && inputs.allSatisfy(\.complete)
        guard separate || !reading.requiresIndependentMic else { return nil }
        for other in inputs where other.stream != best.stream {
            guard best.peak > 64 * other.peak, best.power > 64 * other.power else { return nil }
            // A quiet, unrelated voice need not produce a pitch. Ignore the noise floor
            // below -36 dB relative to the lead. Only a normal-confidence pitch
            // can veto an otherwise matching copy on another mic.
            if separate, other.power * 4000 > best.power,
               !best.matchesEnvelope(of: other) || best.unrelated(to: other) { return nil }
            if let second = other.reading, !second.requiresIndependentMic, abs(second.pitch - reading.pitch) > 1
                || abs(second.brightness - reading.brightness) > 3 { return nil }
        }
        if separate {
            reading.microphone = SpeakerMicrophone(mediaID: mediaID, stream: best.stream)
        }
        return reading
    }
}
