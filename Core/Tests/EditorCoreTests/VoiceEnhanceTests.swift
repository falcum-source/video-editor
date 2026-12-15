import XCTest
@testable import EditorCore

class VoiceEnhanceTests: XCTestCase {
    let rate = 48_000.0

    // MARK: Synthetic sound

    /// A voice-like sound: a gliding pitch (170…210 Hz) with harmonics shaped by three formants, spoken in
    /// syllables of 0.25 s with 0.15 s pauses. Peaks around 0.3. With `sibilance`, every third syllable ends in a
    /// loud "s" (noise around 7 kHz).
    func voice(seconds: Double, sibilance: Bool = false, level: Double = 1) -> [Float] {
        let count = Int(seconds * rate)
        var out = [Float](repeating: 0, count: count)
        var phase = 0.0
        var noise = NoiseSource(seed: 99)
        var hiss = BiquadMemory(), hiss2 = BiquadMemory()
        let band = BiquadSection.bandPass(frequency: 7000, q: 1.5, sampleRate: rate)
        func formants(_ f: Double) -> Double {
            func bell(_ c: Double, _ w: Double) -> Double { 1 / (1 + pow((f - c) / w, 2)) }
            return 0.15 + bell(600, 150) + 0.6 * bell(1200, 200) + 0.35 * bell(2600, 300)
        }
        let harmonics = 30
        var weights = [Double](repeating: 0, count: harmonics)
        for i in 0..<count {
            let t = Double(i) / rate
            let f0 = 190 + 20 * sin(2 * Double.pi * 0.7 * t)
            phase += f0 / rate
            if phase > 1 { phase -= 1 }
            if i % 64 == 0 {
                for k in 0..<harmonics { weights[k] = f0 * Double(k + 1) < 7000 ? formants(f0 * Double(k + 1)) / Double(k + 1) : 0 }
            }
            var v = 0.0
            for k in 0..<harmonics where weights[k] > 0 { v += weights[k] * sin(2 * Double.pi * phase * Double(k + 1)) }
            // Syllables.
            let cycle = t.truncatingRemainder(dividingBy: 0.4)
            var env = 0.0
            if cycle < 0.25 {
                let edge = 0.02
                env = cycle < edge ? cycle / edge : (cycle > 0.25 - edge ? (0.25 - cycle) / edge : 1)
                env = env * env * (3 - 2 * env)
            }
            var y = v * env * 0.25
            if sibilance, Int(t / 0.4) % 3 == 2, cycle > 0.17, cycle < 0.25 {
                let s = hiss2.run(hiss.run(noise.next(), band), band)
                y += s * 0.9
            }
            out[i] = Float(y * level)
        }
        return out
    }

    func hum(seconds: Double, base: Double = 50, amplitude: Double = 0.03) -> [Float] {
        (0..<Int(seconds * rate)).map { i in
            let t = Double(i) / rate
            return Float(amplitude * (sin(2 * .pi * base * t) + 0.5 * sin(2 * .pi * 2 * base * t + 0.3)
                                      + 0.35 * sin(2 * .pi * 3 * base * t + 1.1)))
        }
    }

    func noise(seconds: Double, amplitude: Double, seed: UInt32 = 5) -> [Float] {
        var n = NoiseSource(seed: seed)
        return (0..<Int(seconds * rate)).map { _ in Float(n.next() * amplitude) }
    }

    func add(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map { $0 + $1 } }

    /// The level (RMS) of a frequency in a stretch, by correlation.
    func level(of frequency: Double, in x: ArraySlice<Float>) -> Double {
        var re = 0.0, im = 0.0
        for (k, v) in x.enumerated() {
            let a = 2 * Double.pi * frequency * Double(k) / rate
            re += Double(v) * cos(a); im += Double(v) * sin(a)
        }
        return sqrt(re * re + im * im) / Double(x.count) * sqrt(2)
    }

    func rms(_ x: ArraySlice<Float>) -> Double {
        sqrt(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count)))
    }

    func db(_ x: Double) -> Double { 20 * log10(max(x, 1e-12)) }

    /// RMS of the samples inside the syllables' pauses (the middle of each pause) from `from` seconds on.
    func pauseLevel(_ x: [Float], from: Double) -> Double {
        var sum = 0.0, n = 0
        for i in Int(from * rate)..<x.count {
            let cycle = (Double(i) / rate).truncatingRemainder(dividingBy: 0.4)
            if cycle > 0.29, cycle < 0.37 { sum += Double(x[i]) * Double(x[i]); n += 1 }
        }
        return sqrt(sum / Double(max(n, 1)))
    }

    /// The energy of a band (a fourth-order band pass) over a stretch.
    func bandEnergy(_ x: [Float], _ f: Double, q: Double, in range: Range<Int>) -> Double {
        var a = BiquadMemory(), b = BiquadMemory()
        let s = BiquadSection.bandPass(frequency: f, q: q, sampleRate: rate)
        var e = 0.0
        for i in 0..<range.upperBound {
            let y = b.run(a.run(Double(x[i]), s), s)
            if i >= range.lowerBound { e += y * y }
        }
        return e
    }

    func enhancer(_ strength: Double, mic: VoiceMic = .general, channels: Int = 1) -> VoiceEnhancer {
        let e = VoiceEnhancer(mic: mic, sampleRate: rate, channels: channels)
        e.set(strength: strength)
        return e
    }

    /// Runs on copies of `input` (`channels` alike) in blocks, `strength(blockIndex)` before each block; the
    /// output as it comes (late by `latency`).
    func run(_ e: VoiceEnhancer, _ input: [Float], block: Int = 512, channels: Int = 1,
             strength: ((Int) -> Double)? = nil) -> [[Float]] {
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
            if let strength { e.set(strength: strength(index)) }
            for c in 0..<channels { pointers[c] = buffers[c] + start }
            e.process(UnsafePointer(pointers), count: channels, frames: n)
            start += n; index += 1
        }
        return buffers.map { Array(UnsafeBufferPointer(start: $0, count: input.count)) }
    }

    // MARK: The sound

    func testDryPathRejectsNonFiniteInput() {
        let output = enhancer(0).processWhole([.nan, .infinity, -.infinity, 0.125])
        XCTAssertEqual(output, [0, 0, 0, 0.125])
    }

    func testStrengthZeroIsTheSoundItselfDelayedBitForBit() {
        let input = add(add(voice(seconds: 1, sibilance: true), hum(seconds: 1)), noise(seconds: 1, amplitude: 0.01))
        let e = enhancer(0, channels: 2)
        let out = run(e, input, block: 333, channels: 2)
        let l = e.latency
        XCTAssertGreaterThan(l, 0)
        for c in 0..<2 {
            XCTAssertTrue(out[c][0..<l].allSatisfy { $0 == 0 })
            XCTAssertEqual(Array(out[c][l...]), Array(input[..<(input.count - l)]))
        }
    }

    func testHumIsTakenDownByMoreThan20dB() {
        for base in [50.0, 60.0] {
            let seconds = 4.0
            let input = add(add(voice(seconds: seconds), hum(seconds: seconds, base: base)),
                            noise(seconds: seconds, amplitude: 0.002))
            let e = enhancer(1)
            let out = e.processWhole(input)
            XCTAssertEqual(e.detectedHum, base)
            let from = Int(2.0 * rate)
            for h in 1...3 {
                let f = base * Double(h)
                let before = level(of: f, in: input[from...]), after = level(of: f, in: out[from...])
                XCTAssertLessThan(db(after) - db(before), -20, "\(f) Hz")
            }
        }
    }

    func testNoHumIsFoundInCleanSpeechOrNoise() {
        let input = add(voice(seconds: 3), noise(seconds: 3, amplitude: 0.01))
        let e = enhancer(1)
        _ = e.processWhole(input)
        XCTAssertNil(e.detectedHum)
    }

    func testNoiseFloorComesDownAndSpeechStays() {
        let seconds = 4.0
        let clean = voice(seconds: seconds)
        let input = add(clean, noise(seconds: seconds, amplitude: 0.01))
        let out = enhancer(1).processWhole(input)
        // The pauses: mostly noise.
        let noiseBefore = pauseLevel(input, from: 2), noiseAfter = pauseLevel(out, from: 2)
        XCTAssertLessThan(db(noiseAfter) - db(noiseBefore), -10)
        // The speech band: each formant region within a few dB of what it was (the EQ moves it a little).
        let range = Int(2 * rate)..<input.count
        for f in [600.0, 1200.0, 2600.0] {
            let change = 10 * log10(bandEnergy(out, f, q: 2, in: range) / bandEnergy(clean, f, q: 2, in: range))
            XCTAssertGreaterThan(change, -6, "\(f) Hz")
            XCTAssertLessThan(change, 9, "\(f) Hz")
        }
    }

    func testSibilanceIsTamed() {
        let seconds = 4.0
        let input = voice(seconds: seconds, sibilance: true)
        let out = enhancer(1).processWhole(input)
        let range = Int(1.2 * rate)..<input.count
        // The "s" (7 kHz) against the vowels (1.2 kHz), before and after: the s comes down against the voice even
        // though the EQ lifts presence and air.
        let before = bandEnergy(input, 7000, q: 1.5, in: range) / bandEnergy(input, 1200, q: 1.5, in: range)
        let after = bandEnergy(out, 7000, q: 1.5, in: range) / bandEnergy(out, 1200, q: 1.5, in: range)
        XCTAssertLessThan(10 * log10(after / before), -2)
    }

    func testRumbleAndPlosivesComeDown() {
        let seconds = 3.0
        var input = voice(seconds: seconds)
        // A "p": a 40 ms thump at 60 Hz… with a 30 Hz rumble under everything.
        for i in input.indices {
            let t = Double(i) / rate
            input[i] += Float(0.02 * sin(2 * .pi * 30 * t))
            let p = t.truncatingRemainder(dividingBy: 0.8)
            if p < 0.04 { input[i] += Float(0.5 * sin(.pi * p / 0.04) * sin(2 * .pi * 90 * p)) }
        }
        let out = enhancer(1, mic: .headset).processWhole(input)
        let from = Int(1 * rate)
        XCTAssertLessThan(db(level(of: 30, in: out[from...])) - db(level(of: 30, in: input[from...])), -15)
        // The thumps' peaks.
        var before = 0.0, after = 0.0
        for i in from..<input.count where (Double(i) / rate).truncatingRemainder(dividingBy: 0.8) < 0.04 {
            before = max(before, Double(abs(input[i]))); after = max(after, Double(abs(out[i])))
        }
        XCTAssertLessThan(after, before * 0.7)
    }

    func testMouthClicksAreSoftened() {
        let seconds = 2.0
        let clean = voice(seconds: seconds, level: 0.5)
        var input = clean
        // Short sharp clicks in the pauses and the words.
        var clicks: [Int] = []
        var t = 0.83
        while t < seconds - 0.1 { clicks.append(Int(t * rate)); t += 0.27 }
        for c in clicks { for k in 0..<12 { input[c + k] += Float((k % 2 == 0 ? 0.3 : -0.3) * exp(-Double(k) / 4)) } }
        // What of each click is left (against the same chain on the voice alone), with the click softening and
        // without it.
        func left(_ clickShare: Double) -> Double {
            var recipe = VoiceMic.headset.recipe
            recipe.clicks = clickShare
            let a = VoiceEnhancer(mic: .headset, recipe: recipe, sampleRate: rate, channels: 1)
            let b = VoiceEnhancer(mic: .headset, recipe: recipe, sampleRate: rate, channels: 1)
            a.set(strength: 1); b.set(strength: 1)
            let reference = a.processWhole(clean), out = b.processWhole(input)
            var e = 0.0
            for c in clicks { for k in -24..<48 { let d = Double(out[c + k] - reference[c + k]); e += d * d } }
            return e
        }
        XCTAssertLessThan(10 * log10(left(1) / left(0)), -3)
    }

    func testDereverbTurnsDownATail() {
        // A held chord and its room tail (60 dB in 0.5 s): with de-reverb the tail is quieter, the chord about the
        // same.
        let count = Int(rate * 1.5)
        let x: [Float] = (0..<count).map { i in
            let t = Double(i) / rate
            let env = t < 0.3 ? 1 : exp(-(t - 0.3) * 6.9 / 0.5)
            return Float(env * (0.2 * sin(2 * .pi * 220 * t) + 0.1 * sin(2 * .pi * 660 * t) + 0.05 * sin(2 * .pi * 1500 * t)))
        }
        func process(_ amount: Double) -> [Float] {
            let d = SpectralDenoiser(sampleRate: rate, channels: 1)
            d.amount = 0.6
            d.dereverb = amount
            d.setProfile(NoiseProfile(sampleRate: rate, frameSize: d.frameSize,
                                      power: Array(repeating: 1e-9, count: d.bins)))
            return d.processWhole(x)
        }
        let dry = process(0), wet = process(1)
        let tail = Int(0.4 * rate)..<Int(0.7 * rate), held = Int(0.1 * rate)..<Int(0.28 * rate)
        XCTAssertLessThan(db(rms(wet[tail])) - db(rms(dry[tail])), -3)
        XCTAssertGreaterThan(db(rms(wet[held])) - db(rms(dry[held])), -3)
    }

    func testDereverbOffLeavesTheDenoiserAsItWas() {
        let x = add(voice(seconds: 1), noise(seconds: 1, amplitude: 0.01))
        let a = SpectralDenoiser(sampleRate: rate, channels: 1), b = SpectralDenoiser(sampleRate: rate, channels: 1)
        b.dereverb = 0
        XCTAssertEqual(a.processWhole(x), b.processWhole(x))
    }

    func testNoClicksWhenTheStrengthSwitchesOrRamps() {
        // Two steady tones in the voice band: any jump shows in the second difference.
        let seconds = 2.0
        let input: [Float] = (0..<Int(seconds * rate)).map { i in
            let t = Double(i) / rate
            return Float(0.2 * sin(2 * .pi * 220 * t) + 0.1 * sin(2 * .pi * 660 * t))
        }
        func roughness(_ y: [Float]) -> Double {
            var m = 0.0
            for i in Int(0.3 * rate)..<(y.count - 2) {
                m = max(m, abs(Double(y[i + 2]) - 2 * Double(y[i + 1]) + Double(y[i])))
            }
            return m
        }
        let steadyOn = roughness(run(enhancer(1), input)[0])
        let steadyOff = roughness(run(enhancer(0), input)[0])
        let steady = max(steadyOn, steadyOff)
        // Switched hard every 0.1 s (about 9 blocks of 512).
        let switched = run(enhancer(0), input) { ($0 / 9) % 2 == 0 ? 0 : 1 }[0]
        XCTAssertLessThan(roughness(switched), steady * 1.5)
        // Ramped up and down, block by block (as keyframes do).
        let ramped = run(enhancer(0), input) { i in let p = Double(i % 60) / 30; return p < 1 ? p : 2 - p }[0]
        XCTAssertLessThan(roughness(ramped), steady * 1.5)
        XCTAssertTrue(switched.allSatisfy(\.isFinite) && ramped.allSatisfy(\.isFinite))
    }

    func testStaysFiniteAndUnderTheCeilingAtExtremes() {
        let count = Int(rate)
        var loud = noise(seconds: 1, amplitude: 1)
        for i in stride(from: 0, to: count, by: 97) { loud[i] = i % 2 == 0 ? 1 : -1 }
        let square: [Float] = (0..<count).map { ($0 / 40) % 2 == 0 ? 1 : -1 }
        let tiny: [Float] = (0..<count).map { _ in 1e-30 }
        let dc = [Float](repeating: 0.9, count: count)
        var broken = voice(seconds: 1)
        broken[1000] = .nan; broken[2000] = .infinity; broken[3000] = -.infinity
        for mic in VoiceMic.allCases {
            for input in [loud, square, tiny, dc, broken, [Float](repeating: 0, count: count)] {
                let out = run(enhancer(1, mic: mic, channels: 2), input, channels: 2)
                for c in out {
                    XCTAssertTrue(c.allSatisfy(\.isFinite), "\(mic)")
                    // The limiter's ceiling (−1 dBFS), with a little room for its one-sample catch.
                    XCTAssertLessThanOrEqual(c.map { abs($0) }.max() ?? 0, 0.95, "\(mic)")
                }
            }
        }
        // Not finite strengths count as 0.
        let e = enhancer(.nan)
        XCTAssertEqual(Array(e.processWhole(voice(seconds: 0.2))), voice(seconds: 0.2))
    }

    func testEveryMicIsTunedDifferently() {
        let recipes = VoiceMic.allCases.map(\.recipe)
        XCTAssertEqual(Set(recipes).count, VoiceMic.allCases.count)
        XCTAssertEqual(VoiceMic.phone.recipe.air, 0)
        XCTAssertGreaterThan(VoiceMic.laptop.recipe.noise, VoiceMic.headset.recipe.noise)
        for mic in VoiceMic.allCases { XCTAssertFalse(mic.title.isEmpty || mic.summary.isEmpty || mic.symbol.isEmpty) }
    }

    func testResetForgetsTheSoundButKeepsTheHum() {
        let input = add(voice(seconds: 3), hum(seconds: 3))
        let e = enhancer(1)
        _ = e.processWhole(input)
        XCTAssertEqual(e.detectedHum, 50)
        e.reset()
        XCTAssertEqual(e.detectedHum, 50)
        let out = e.processWhole([Float](repeating: 0, count: 4096))
        XCTAssertTrue(out.allSatisfy { $0 == 0 })
    }

    // MARK: The model

    func setup() throws -> (Project, Clip, Clip, UUID) {
        var (p, _, audio, image, v1, a1) = makeProject()
        let voice = try p.append(media: audio, toTrack: a1)
        let picture = try p.append(media: image, toTrack: v1)
        return (p, voice, picture, a1)
    }

    func testEnhanceVoiceAddsOnceThenTunes() throws {
        var (p, clip, picture, _) = try setup()
        let e = try p.enhanceVoice(clip.id, strength: 0.4)
        XCTAssertEqual(e.kind, .enhanceVoice)
        XCTAssertEqual(e.voiceMic, .general)
        XCTAssertEqual(e.value("strength", at: .zero), 0.4, accuracy: 1e-12)
        // Again: the same effect, with keyframes replaced by the one value and the mic changed.
        try p.setAudioEffectKeyframing(true, parameter: "strength", of: e.id, in: clip.id, at: Time(seconds: 1))
        try p.setAudioEffectEnabled(e.id, in: clip.id, false)
        let again = try p.enhanceVoice(clip.id, strength: 2, mic: .headset)
        XCTAssertTrue(again.enabled)
        XCTAssertEqual(again.id, e.id)
        XCTAssertEqual(p.clip(clip.id)!.audioEffects.count, 1)
        XCTAssertEqual(again.parameters["strength"], Animatable(value: 1))
        XCTAssertEqual(again.voiceMic, .headset)
        try p.setVoiceMic(.laptop, of: e.id, in: clip.id)
        XCTAssertEqual(p.clip(clip.id)!.audioEffects[0].voiceMic, .laptop)
        XCTAssertEqual(p.problems(), [])
        // Refused: no sound, not a number, the wrong kind.
        XCTAssertThrowsError(try p.enhanceVoice(picture.id, strength: 1)) { XCTAssertEqual($0 as? EditError, .noSound) }
        XCTAssertThrowsError(try p.enhanceVoice(clip.id, strength: .nan))
        let eq = try p.addAudioEffect(.equalizer, to: clip.id)
        XCTAssertThrowsError(try p.setVoiceMic(.phone, of: eq.id, in: clip.id))
        XCTAssertNil(eq.voiceMic)
        // A learned noise profile is taken.
        let profile = NoiseProfile(sampleRate: rate, frameSize: 1024, power: Array(repeating: 1e-6, count: 513))
        try p.setNoiseProfile(profile, of: e.id, in: clip.id)
        XCTAssertEqual(p.clip(clip.id)!.audioEffects[0].noiseProfile, profile)
        XCTAssertThrowsError(try p.setNoiseProfile(profile, of: eq.id, in: clip.id))
    }

    func testProblemsSeeAMissingMicrophone() throws {
        var (p, clip, _, a1) = try setup()
        try p.enhanceVoice(clip.id, strength: 1)
        let t = p.tracks.firstIndex { $0.id == a1 }!
        var broken = p
        broken.tracks[t].clips[0].audioEffects[0].voiceMic = nil
        XCTAssertFalse(broken.problems().isEmpty)
        broken = p
        broken.tracks[t].clips[0].audioEffects.append(AudioEffect(kind: .compressor))
        broken.tracks[t].clips[0].audioEffects[1].voiceMic = .phone
        XCTAssertFalse(broken.problems().isEmpty)
    }

    func testSavesAndOpensAndOlderFilesStillOpen() throws {
        var (p, clip, _, _) = try setup()
        let e = try p.enhanceVoice(clip.id, strength: 0.8, mic: .deskMic)
        try p.setAudioEffectKeyframing(true, parameter: "strength", of: e.id, in: clip.id, at: Time(seconds: 1))
        try p.setAudioEffectParameter("strength", of: e.id, in: clip.id, to: 0.2, at: Time(seconds: 3))
        let data = try JSONEncoder().encode(p)
        let back = try JSONDecoder().decode(Project.self, from: data)
        XCTAssertEqual(back, p)
        XCTAssertEqual(back.problems(), [])
        // An effect saved without a microphone (or with one this version doesn't know) opens as general; other
        // kinds never get one.
        var json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(e)) as! [String: Any]
        json["voiceMic"] = nil
        var decoded = try JSONDecoder().decode(AudioEffect.self, from: try JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.voiceMic, .general)
        json["voiceMic"] = "vintageRibbon"
        decoded = try JSONDecoder().decode(AudioEffect.self, from: try JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.voiceMic, .general)
        var eq = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(AudioEffect(kind: .equalizer))) as! [String: Any]
        eq["voiceMic"] = "phone"
        XCTAssertNil(try JSONDecoder().decode(AudioEffect.self, from: try JSONSerialization.data(withJSONObject: eq)).voiceMic)
        // An older effect of another kind has no voiceMic key at all.
        XCTAssertNil((try JSONSerialization.jsonObject(with: try JSONEncoder().encode(AudioEffect(kind: .denoise))) as! [String: Any])["voiceMic"])
    }

    func testWorksAsAMixEffect() throws {
        var (p, _, _, a1) = try setup()
        let e = try p.addMixEffect(.enhanceVoice, to: .track(a1))
        XCTAssertEqual(e.voiceMic, .general)
        try p.setMixVoiceMic(.phone, of: e.id, in: .track(a1))
        XCTAssertEqual(p.mixEffects(.track(a1)).first?.voiceMic, .phone)
        XCTAssertEqual(p.problems(), [])
    }

    func testVoiceLevelCorrections() {
        func report(_ lufs: Double?) -> LoudnessReport {
            LoudnessReport(integrated: lufs, loudnessRange: 0, truePeak: nil, samplePeak: nil, maxMomentary: nil,
                           maxShortTerm: nil, seconds: 10)
        }
        XCTAssertEqual(VoiceLevel.correction(report(-26), target: -16)!, 10, accuracy: 1e-12)
        XCTAssertEqual(VoiceLevel.correction(report(-10), target: -16)!, -6, accuracy: 1e-12)
        XCTAssertNil(VoiceLevel.correction(report(-16.3), target: -16))
        XCTAssertNil(VoiceLevel.correction(report(nil), target: -16))
        XCTAssertNil(VoiceLevel.correction(report(-.infinity), target: -16))
        // Kept to the offered targets and step.
        XCTAssertEqual(VoiceLevel.correction(report(-30), target: 0)!, 20, accuracy: 1e-12)
        XCTAssertEqual(VoiceLevel.correction(report(-80), target: -16)!, VoiceLevel.stepRange.upperBound)
    }

    func testVoiceClipsAreEachSoundOnce() throws {
        var (p, clip, picture, a1) = try setup()
        let second = try p.append(media: p.clip(clip.id)!.mediaID, toTrack: a1)
        XCTAssertEqual(p.voiceClips(for: [clip.id, clip.id, picture.id]), [clip.id])
        XCTAssertEqual(p.voiceClips(for: [clip.id], wholeTracks: true), [clip.id, second.id])
        XCTAssertEqual(p.voiceClips(for: [picture.id], wholeTracks: true), [])
    }

    func testActionsAreListed() {
        XCTAssertNotNil(ActionSpec.all.first { $0.id == "audio.enhanceVoice" })
        XCTAssertEqual(ActionSpec.all.first { $0.id == "audio.makeVoiceLevel" }?.parameter?.defaultValue,
                       .number(VoiceLevel.defaultTarget))
    }
}

