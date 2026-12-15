import XCTest
@testable import EditorCore

final class SoundMoodTests: XCTestCase {
    let rate = 48_000.0

    // MARK: Helpers

    func sine(_ frequency: Double, seconds: Double = 1, amplitude: Double = 0.3) -> [Float] {
        (0..<Int(seconds * rate)).map { Float(amplitude * sin(2 * Double.pi * frequency * Double($0) / rate)) }
    }

    func noise(seconds: Double = 1, amplitude: Double = 0.5, seed: UInt32 = 7) -> [Float] {
        var n = NoiseSource(seed: seed)
        return (0..<Int(seconds * rate)).map { _ in Float(n.next() * amplitude) }
    }

    /// Runs a processor on stereo copies of `input` in blocks, `settings(blockIndex)` before each block.
    func run(_ p: SoundMoodProcessor, _ input: [Float], block: Int = 512, channels: Int = 2,
             settings: ((Int) -> (Double, Double, Double, Double))? = nil) -> [[Float]] {
        let buffers = (0..<channels).map { _ -> UnsafeMutablePointer<Float> in
            let b = UnsafeMutablePointer<Float>.allocate(capacity: max(1, input.count))
            b.initialize(from: input, count: input.count)
            return b
        }
        defer { for b in buffers { b.deallocate() } }
        let pointers = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: channels)
        defer { pointers.deallocate() }
        var start = 0, index = 0
        while start < input.count {
            let n = min(block, input.count - start)
            if let settings {
                let s = settings(index)
                p.set(amount: s.0, tone: s.1, space: s.2, character: s.3)
            }
            for c in 0..<channels { pointers[c] = buffers[c] + start }
            p.process(UnsafePointer(pointers), count: channels, frames: n)
            start += n; index += 1
        }
        return buffers.map { Array(UnsafeBufferPointer(start: $0, count: input.count)) }
    }

    func full(_ mood: SoundMood, amount: Double = 1, tone: Double = 0, space: Double = 1, character: Double = 1,
              channels: Int = 2) -> SoundMoodProcessor {
        let p = SoundMoodProcessor(mood: mood, sampleRate: rate, channels: channels)
        p.set(amount: amount, tone: tone, space: space, character: character)
        return p
    }

    /// The level (RMS) of a frequency in a stretch, by correlation.
    func level(of frequency: Double, in x: ArraySlice<Float>) -> Double {
        var re = 0.0, im = 0.0
        for (k, v) in x.enumerated() {
            let a = 2 * Double.pi * frequency * Double(k) / rate
            re += Double(v) * cos(a); im += Double(v) * sin(a)
        }
        return sqrt(re * re + im * im) / Double(x.count) * sqrt(2)
    }

    func db(_ x: Double) -> Double { 20 * log10(max(x, 1e-12)) }

    /// How much a sine at `frequency` comes through a mood (dB), measured after it settles.
    func response(_ mood: SoundMood, _ frequency: Double, tone: Double = 0) -> Double {
        let p = full(mood, tone: tone)
        let out = run(p, sine(frequency, seconds: 0.6))
        let tail = out[0][Int(0.3 * rate)...]
        return db(level(of: frequency, in: tail) / (0.3 / sqrt(2)))
    }

    // MARK: Filters

    func testLowPassFallsAwayAboveTheCutoffAndRingsWithResonance() {
        let flat = MoodFilters.lowPass(frequency: 1000, sampleRate: rate)
        XCTAssertEqual(db(flat.magnitude(at: 100, sampleRate: rate)), 0, accuracy: 0.1)
        XCTAssertEqual(db(flat.magnitude(at: 1000, sampleRate: rate)), -3, accuracy: 0.1)
        XCTAssertLessThan(db(flat.magnitude(at: 4000, sampleRate: rate)), -22)   // 12 dB an octave
        XCTAssertLessThan(db(flat.magnitude(at: 8000, sampleRate: rate)), -34)
        let resonant = MoodFilters.lowPass(frequency: 1000, q: 4, sampleRate: rate)
        XCTAssertEqual(db(resonant.magnitude(at: 1000, sampleRate: rate)), db(4), accuracy: 0.2)
        let bell = MoodFilters.peak(frequency: 500, q: 2, gain: 6, sampleRate: rate)
        XCTAssertEqual(db(bell.magnitude(at: 500, sampleRate: rate)), 6, accuracy: 0.05)
        XCTAssertEqual(db(bell.magnitude(at: 8000, sampleRate: rate)), 0, accuracy: 0.2)
        let shelf = MoodFilters.lowShelf(frequency: 200, gain: 5, sampleRate: rate)
        XCTAssertEqual(db(shelf.magnitude(at: 20, sampleRate: rate)), 5, accuracy: 0.2)
        XCTAssertEqual(db(shelf.magnitude(at: 10_000, sampleRate: rate)), 0, accuracy: 0.1)
    }

    func testMuffledMoodsTakeTheHighsAway() {
        for mood in [SoundMood.behindWall, .underwater, .muffled, .earRinging] {
            let low = response(mood, 150), high = response(mood, 5000)
            XCTAssertGreaterThan(low - high, 40, "\(mood): \(low) vs \(high)")
            XCTAssertGreaterThan(low, -14, "\(mood) keeps the lows")
        }
        // Next room and far away: duller, not as much.
        XCTAssertGreaterThan(response(.nextRoom, 200) - response(.nextRoom, 6000), 20)
        XCTAssertGreaterThan(response(.farAway, 600) - response(.farAway, 8000), 15)
        // Tone moves the muffle: brighter lets more through.
        XCTAssertGreaterThan(response(.behindWall, 2000, tone: 1), response(.behindWall, 2000, tone: -1) + 10)
    }

    func testDevicesAreBandLimited() {
        for mood in [SoundMood.phoneCall, .walkieTalkie, .megaphone] {
            let mid = response(mood, 1500)
            XCTAssertGreaterThan(mid - response(mood, 80), 20, "\(mood) cuts the lows")
            XCTAssertGreaterThan(mid - response(mood, 10_000), 20, "\(mood) cuts the highs")
        }
        XCTAssertGreaterThan(response(.smallSpeaker, 2500) - response(.smallSpeaker, 100), 20)
    }

    func testDistortionAndShapes() {
        XCTAssertEqual(SoftClip.shape(1, drive: 5), 1, accuracy: 1e-12)
        XCTAssertEqual(SoftClip.shape(-1, drive: 5), -1, accuracy: 1e-12)
        XCTAssertEqual(SoftClip.shape(0.3, drive: 0), 0.3)
        XCTAssertGreaterThan(SoftClip.shape(0.3, drive: 5), 0.3)   // quiet parts come up: crunch
        XCTAssertLessThanOrEqual(abs(SoftClip.shape(3, drive: 5)), 1.01)
        var ring = RingModulator(frequency: 100, sampleRate: rate)
        XCTAssertEqual(ring.gain(depth: 0), 1)
        var tone = ToneGenerator(frequency: 3600, sampleRate: rate, attack: 0.01, release: 0.05)
        var peak = 0.0
        for _ in 0..<Int(rate * 0.2) { peak = max(peak, abs(tone.next(level: 0.5))) }
        XCTAssertEqual(peak, 0.5, accuracy: 0.01)
        for _ in 0..<Int(rate * 0.5) { _ = tone.next(level: 0) }
        XCTAssertEqual(tone.level, 0, accuracy: 1e-4)
    }

    func testPitchMoodsMoveThePitch() {
        // The pitch by zero crossings (the two heads' crossfades smear a spectrum, not the crossings).
        func pitch(_ out: [Float]) -> Double {
            let tail = Array(out[Int(0.3 * rate)...])
            var crossings = 0
            for i in 1..<tail.count where (tail[i - 1] < 0) != (tail[i] < 0) { crossings += 1 }
            return Double(crossings) / 2 / (Double(tail.count) / rate)
        }
        let base = 300.0
        XCTAssertEqual(pitch(run(full(.chipmunk), sine(base, seconds: 1))[0]), base * pow(2, 7 / 12), accuracy: 15)
        XCTAssertEqual(pitch(run(full(.deepVoice), sine(base, seconds: 1))[0]), base * pow(2, -6 / 12), accuracy: 15)
        XCTAssertEqual(pitch(run(full(.chipmunk, amount: 0.5), sine(base, seconds: 1))[0]), base * pow(2, 3.5 / 12),
                       accuracy: 15)
    }

    func testRingingAfterABlastIsAToneThatFadesWithTheAmount() {
        let silence = [Float](repeating: 0, count: Int(rate * 0.5))
        let loud = run(full(.earRinging), silence)[0]
        let ring = level(of: 3600, in: loud[Int(0.2 * rate)...]) * sqrt(2)
        XCTAssertEqual(db(ring), -16, accuracy: 1)
        let half = run(full(.earRinging, amount: 0.5), silence)[0]
        XCTAssertEqual(db(level(of: 3600, in: half[Int(0.2 * rate)...]) * sqrt(2)), -16 + db(0.25), accuracy: 1)   // amount squared
        XCTAssertEqual(run(full(.earRinging, character: 0), silence)[0].map { abs($0) }.max(), 0)
    }

    func testWalkieTalkieHissOnlyWhileThereIsSoundThenASquelch() {
        var input = sine(1500, seconds: 0.6)
        input += [Float](repeating: 0, count: Int(rate * 0.8))
        let out = run(full(.walkieTalkie), input)[0]
        func rms(_ a: Double, _ b: Double) -> Double {
            let s = out[Int(a * rate)..<Int(b * rate)]
            return sqrt(s.reduce(0) { $0 + Double($1) * Double($1) } / Double(s.count))
        }
        XCTAssertGreaterThan(rms(0.3, 0.55), rms(0.62, 0.72) * 3, "the sound")
        XCTAssertGreaterThan(rms(0.8, 0.9), 0.003, "the squelch")
        XCTAssertLessThan(rms(1.1, 1.4), 1e-4, "quiet after")
    }

    // MARK: Amount

    func testAmountZeroLeavesTheSoundUntouched() {
        let input = noise(seconds: 0.3)
        for mood in SoundMood.allCases {
            let out = run(full(mood, amount: 0, tone: 1, space: 2, character: 2), input)
            XCTAssertEqual(out[0], input, "\(mood)")
            XCTAssertEqual(out[1], input, "\(mood)")
        }
        // Back to 0 after playing: untouched again once it has glided down.
        let p = full(.underwater)
        let out = run(p, input + input) { $0 < 10 ? (1, 0, 1, 1) : (0, 0, 1, 1) }
        let back = Int(0.2 * rate) + input.count
        XCTAssertEqual(Array(out[0][back...]), Array((input + input)[back...]))
    }

    func testAmountOneIsTheFullMood() {
        // Behind a wall at 1: 5 kHz all but gone; at 0.5 the cutoff sits about halfway (log) between.
        let at1 = response(.behindWall, 3000)
        let p = full(.behindWall, amount: 0.5)
        let out = run(p, sine(3000, seconds: 0.6))
        let at05 = db(level(of: 3000, in: out[0][Int(0.3 * rate)...]) / (0.3 / sqrt(2)))
        XCTAssertLessThan(at1, -30)
        XCTAssertGreaterThan(at05, at1 + 10)
        XCTAssertLessThan(at05, -2)
    }

    func testEveryMoodStaysFiniteAndBounded() {
        let input = noise(seconds: 0.5, amplitude: 0.9)
        for mood in SoundMood.allCases {
            for (space, character) in [(1.0, 1.0), (2.0, 2.0), (0.0, 0.0)] {
                let out = run(full(mood, space: space, character: character, channels: 1), input, channels: 1)[0]
                let peak = out.map { abs(Double($0)) }.max() ?? 0
                XCTAssertTrue(out.allSatisfy { $0.isFinite }, "\(mood)")
                XCTAssertLessThan(peak, 3, "\(mood) space \(space) character \(character)")
                XCTAssertNotEqual(out, input, "\(mood) does something")
            }
        }
    }

    func testAutomatingTheAmountDoesNotClick() {
        // A low sine changes little from one sample to the next; turning a mood on or off at once (or a fast
        // keyframe) must not make a step much bigger than the mood itself makes when steady.
        let input = sine(220, seconds: 1.6)
        func maxStep(_ x: [Float], from: Int = 0) -> Double {
            var m = 0.0
            for i in max(from, 1)..<x.count { m = max(m, abs(Double(x[i]) - Double(x[i - 1]))) }
            return m
        }
        let dryStep = maxStep(input)
        for mood in SoundMood.allCases {
            let steady = maxStep(run(full(mood), input)[0], from: Int(0.3 * rate))
            // Blocks of 512: off, on at once, off at once, then a ramp up and down.
            let p = full(mood, amount: 0)
            let out = run(p, input) { b in
                switch b {
                case ..<20: return (0, 0, 1, 1)
                case ..<60: return (1, 0, 1, 1)
                case ..<90: return (0, 0, 1, 1)
                default: return (min(1, Double(b - 90) / 20), 0, 1, 1)
                }
            }
            let bound = max(steady, dryStep) * 1.6 + 0.01
            XCTAssertLessThan(maxStep(out[0]), bound, "\(mood): steady \(steady)")
        }
    }

    // MARK: Model

    func testMoodEffectsSaveAndOpen() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        let song = try p.append(media: audio, toTrack: a1)
        let wall = try p.addSoundMood(.behindWall, to: song.id)
        XCTAssertEqual(wall.kind, .mood)
        XCTAssertEqual(wall.mood, .behindWall)
        XCTAssertEqual(wall.title, "Behind a wall")
        XCTAssertEqual(wall.value("amount", at: .zero), 1)
        try p.setSoundMood(.underwater, of: wall.id, in: song.id)
        try p.setAudioEffectKeyframing(true, parameter: "amount", of: wall.id, in: song.id, at: s(1))
        try p.setAudioEffectParameter("amount", of: wall.id, in: song.id, to: 0, at: s(2))
        XCTAssertEqual(p.clip(song.id)?.audioEffects.first?.mood, .underwater)
        let lp = try p.addAudioEffect(.lowPass, to: song.id)
        XCTAssertThrowsError(try p.setSoundMood(.robot, of: lp.id, in: song.id))
        XCTAssertNil(lp.mood)
        XCTAssertEqual(lp.title, "Low pass")
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertEqual(p.problems(), [])

        // Only moods write a mood.
        let lpJSON = String(decoding: try JSONEncoder().encode(lp), as: UTF8.self)
        XCTAssertFalse(lpJSON.contains("mood"))

        // A mood this version doesn't know opens as the first one; a mood effect without one too.
        let id = UUID().uuidString
        let future = #"{"id":"\#(id)","kind":"mood","mood":"spaceStation","parameters":{"amount":{"value":0.5,"keyframes":[]}}}"#
        let opened = try JSONDecoder().decode(AudioEffect.self, from: Data(future.utf8))
        XCTAssertEqual(opened.mood, .behindWall)
        XCTAssertEqual(opened.value("amount", at: .zero), 0.5)
        XCTAssertEqual(opened.value("character", at: .zero), 1)
        let bare = #"{"id":"\#(id)","kind":"mood"}"#
        XCTAssertEqual(try JSONDecoder().decode(AudioEffect.self, from: Data(bare.utf8)).mood, .behindWall)

        // A wrong pairing shows as a problem.
        var broken = p
        let t = try XCTUnwrap(broken.tracks.firstIndex { $0.id == a1 })
        broken.tracks[t].clips[0].audioEffects[1].mood = .robot
        XCTAssertFalse(broken.problems().isEmpty)
    }

    func testOldLowPassOpensWithFlatResonance() throws {
        let json = #"{"id":"\#(UUID().uuidString)","kind":"lowPass","parameters":{"frequency":{"value":600,"keyframes":[]}}}"#
        let old = try JSONDecoder().decode(AudioEffect.self, from: Data(json.utf8))
        XCTAssertEqual(old.value("frequency", at: .zero), 600)
        XCTAssertEqual(old.value("resonance", at: .zero), 0.7071)
        XCTAssertEqual(AudioEffectKind.lowPass.parameter("frequency")?.range.lowerBound, 50)
        XCTAssertEqual(AudioEffectKind.highPass.parameter("resonance")?.defaultValue, 0.7071)
    }

    func testRingingFadesBackFromWhereItIsPut() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        let song = try p.append(media: audio, toTrack: a1)
        let ring = try p.addSoundMood(.earRinging, to: song.id, at: s(1))
        let amount = try XCTUnwrap(ring.parameters["amount"])
        XCTAssertEqual(amount.keyframes.count, 3)
        XCTAssertEqual(ring.value("amount", at: song.sourceTime(at: s(1.2))), 1)
        XCTAssertEqual(ring.value("amount", at: song.sourceTime(at: s(6))), 0)
        let mid = ring.value("amount", at: song.sourceTime(at: s(3.5)))
        XCTAssertGreaterThan(mid, 0); XCTAssertLessThan(mid, 1)
        // Without a time, or a mood that stays: no keyframes.
        XCTAssertEqual(try p.addSoundMood(.earRinging, to: song.id).parameters["amount"]?.keyframes, [])
        XCTAssertEqual(try p.addSoundMood(.robot, to: song.id, at: s(1)).parameters["amount"]?.keyframes, [])
        XCTAssertEqual(p.problems(), [])
    }

    func testEveryMoodHasAnAction() {
        for mood in SoundMood.allCases {
            let action = ActionSpec.find("audio.mood.\(mood.rawValue)")
            XCTAssertNotNil(action, mood.rawValue)
            XCTAssertEqual(action?.category, .audio)
            XCTAssertFalse(mood.title.isEmpty); XCTAssertFalse(mood.summary.isEmpty); XCTAssertFalse(mood.symbol.isEmpty)
        }
        XCTAssertEqual(Set(SoundMood.allCases.map(\.title)).count, SoundMood.allCases.count)
        XCTAssertEqual(Set(SoundMood.allCases.map(\.group)), Set(SoundMood.Group.allCases))
    }
}
