import XCTest
@testable import EditorCore

// Loudness (EBU R128 / BS.1770-4), the true-peak limiter, noise reduction, de-esser, hum removal and the mixer.

/// Interleaved stereo (or mono) sine stretches: (seconds, dBFS peak level, frequency).
private func sine(_ parts: [(seconds: Double, dB: Double)], frequency: Double = 1000, sampleRate: Double = 48_000,
                  channels: Int = 2, phase: Double = 0) -> [Float] {
    var out: [Float] = []
    var n = 0
    for part in parts {
        let a = pow(10, part.dB / 20)
        let count = Int(part.seconds * sampleRate)
        out.reserveCapacity(out.count + count * channels)
        for _ in 0..<count {
            let v = Float(a * sin(2 * Double.pi * frequency * Double(n) / sampleRate + phase))
            for _ in 0..<channels { out.append(v) }
            n += 1
        }
    }
    return out
}

private func meter(_ samples: [Float], sampleRate: Double = 48_000, channels: Int = 2) -> LoudnessMeter {
    let m = LoudnessMeter(sampleRate: sampleRate, channels: channels)
    m.process(samples)
    return m
}

private struct Noise {
    var state: UInt64
    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(Double(state >> 11) / Double(1 << 53) * 2 - 1)
    }
}

private func rms(_ v: ArraySlice<Float>) -> Double {
    sqrt(v.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(1, v.count)))
}

final class LoudnessMeterTests: XCTestCase {
    func testKWeightingAt48kMatchesTheStandard() {
        // BS.1770-4 table 1 and 2.
        let shelf = KWeighting.shelf(sampleRate: 48_000)
        XCTAssertEqual(shelf.b0, 1.53512485958697, accuracy: 1e-7)
        XCTAssertEqual(shelf.b1, -2.69169618940638, accuracy: 1e-7)
        XCTAssertEqual(shelf.b2, 1.19839281085285, accuracy: 1e-7)
        XCTAssertEqual(shelf.a1, -1.69065929318241, accuracy: 1e-7)
        XCTAssertEqual(shelf.a2, 0.73248077421585, accuracy: 1e-7)
        let hp = KWeighting.highPass(sampleRate: 48_000)
        XCTAssertEqual(hp.b0, 1); XCTAssertEqual(hp.b1, -2); XCTAssertEqual(hp.b2, 1)
        XCTAssertEqual(hp.a1, -1.99004745483398, accuracy: 1e-7)
        XCTAssertEqual(hp.a2, 0.99007225036621, accuracy: 1e-7)
    }

    func testKWeightingGainIsTheSameAtOtherRates() {
        func gain(_ rate: Double, _ f: Double) -> Double {
            20 * log10(KWeighting.shelf(sampleRate: rate).magnitude(at: f, sampleRate: rate)
                * KWeighting.highPass(sampleRate: rate).magnitude(at: f, sampleRate: rate))
        }
        // The −0.691 in the loudness formula cancels the filter's gain near 1 kHz.
        XCTAssertEqual(gain(48_000, 997), 0.691, accuracy: 0.01)
        for rate in [44_100.0, 32_000, 96_000, 192_000] {
            for f in [20.0, 100, 1000, 4000, 10_000] {
                XCTAssertEqual(gain(rate, f), gain(48_000, f), accuracy: f > 4000 ? 0.3 : 0.05, "\(rate) \(f)")
            }
        }
        XCTAssertLessThan(gain(48_000, 10), -10)
        XCTAssertEqual(gain(48_000, 10_000), 4, accuracy: 0.3)
    }

    func testReferenceSines() {
        // EBU Tech 3341 case 1: a stereo 1 kHz sine at −23 dBFS reads −23.0 LUFS (momentary, short-term,
        // integrated). The same sine at −20 dBFS is −20 LUFS in stereo; in ONE channel only it is 3 dB less,
        // −23.0 LUFS: a full-scale sine in one channel is −3.01 LUFS (BS.1770's own reference).
        let m = meter(sine([(5, -23)]))
        XCTAssertEqual(m.integrated, -23, accuracy: 0.1)
        XCTAssertEqual(m.momentary, -23, accuracy: 0.1)
        XCTAssertEqual(m.maxMomentary, -23, accuracy: 0.1)
        XCTAssertEqual(m.shortTerm, -23, accuracy: 0.1)
        XCTAssertEqual(meter(sine([(4, -20)])).integrated, -20, accuracy: 0.1)
        XCTAssertEqual(meter(sine([(4, -20)], channels: 1), channels: 1).integrated, -23.01, accuracy: 0.1)
        XCTAssertEqual(meter(sine([(4, 0)], channels: 1), channels: 1).integrated, -3.01, accuracy: 0.1)
        // Tech 3341 case 2.
        XCTAssertEqual(meter(sine([(4, -33)])).integrated, -33, accuracy: 0.1)
        // Another sample rate measures the same.
        XCTAssertEqual(meter(sine([(4, -23)], sampleRate: 44_100), sampleRate: 44_100).integrated, -23, accuracy: 0.1)
    }

    func testGating() {
        // Tech 3341 case 3: the quieter parts are below the relative gate.
        XCTAssertEqual(meter(sine([(10, -36), (60, -23), (10, -36)])).integrated, -23, accuracy: 0.1)
        // Case 4: the −72 dBFS parts are below the absolute gate too.
        XCTAssertEqual(meter(sine([(10, -72), (10, -36), (60, -23), (10, -36), (10, -72)])).integrated, -23,
                       accuracy: 0.1)
        // Case 5: the louder part and the quieter ones together average to −23.
        XCTAssertEqual(meter(sine([(20, -26), (20.1, -20), (20, -26)])).integrated, -23, accuracy: 0.1)
        // Silence has no loudness.
        let quiet = meter([Float](repeating: 0, count: 96_000))
        XCTAssertEqual(quiet.integrated, -.infinity)
        XCTAssertNil(quiet.report.integrated)
        XCTAssertNil(quiet.report.truePeak)
    }

    func testLoudnessRange() {
        // EBU Tech 3342 cases 1 and 2.
        XCTAssertEqual(meter(sine([(20, -20), (20, -30)])).loudnessRange, 10, accuracy: 1)
        XCTAssertEqual(meter(sine([(20, -20), (20, -15)])).loudnessRange, 5, accuracy: 1)
        XCTAssertEqual(meter(sine([(10, -23)])).loudnessRange, 0, accuracy: 0.1)
        XCTAssertEqual(meter(sine([(1, -23)])).loudnessRange, 0)
    }

    func testTruePeak() {
        // Samples of a full-scale sine at a quarter of the sample rate, 45° off: every sample is at ±0.707
        // (−3 dBFS), but the wave between them reaches 0 dBTP.
        let m = meter(sine([(1, 0)], frequency: 12_000, phase: .pi / 4))
        XCTAssertEqual(m.samplePeak, -3.01, accuracy: 0.05)
        XCTAssertEqual(m.truePeak, 0, accuracy: 0.3)
        // A plain 1 kHz sine: the true peak is its level.
        XCTAssertEqual(meter(sine([(1, -6)])).truePeak, -6, accuracy: 0.1)
        // Each interpolator phase passes DC at about unity.
        for phase in TruePeakDetector.phases { XCTAssertEqual(phase.reduce(0, +), 1, accuracy: 0.05) }
    }

    func testStreamingWithoutHistory() {
        let m = LoudnessMeter(sampleRate: 48_000, channels: 2, keepsHistory: false)
        m.process(sine([(1, -23)]))
        XCTAssertEqual(m.momentary, -23, accuracy: 0.1)
        XCTAssertTrue(m.blocks.isEmpty)
        m.reset()
        XCTAssertEqual(m.momentary, -.infinity)
        XCTAssertEqual(m.frames, 0)
    }

    func testTargetsAndReports() throws {
        XCTAssertEqual(LoudnessTarget.streaming.lufs, -14)
        XCTAssertEqual(LoudnessTarget.podcast.lufs, -16)
        XCTAssertEqual(LoudnessTarget.broadcast.lufs, -23)
        XCTAssertEqual(LoudnessTarget.custom(-18).lufs, -18)
        XCTAssertEqual(LoudnessTarget.custom(3).lufs, -5)
        XCTAssertEqual(LoudnessTarget.custom(.nan).lufs, -14)
        XCTAssertEqual(LoudnessTarget.presets.count, 3)
        for t in LoudnessTarget.presets + [.custom(-20)] { XCTAssertFalse(t.title.isEmpty) }
        let report = meter(sine([(3, -23)])).report
        XCTAssertEqual(try XCTUnwrap(report.gain(to: .streaming)), 9, accuracy: 0.1)
        XCTAssertEqual(report.seconds, 3, accuracy: 0.001)
        XCTAssertNil(LoudnessReport.silent.gain(to: .streaming))
        let data = try JSONEncoder().encode(report)
        XCTAssertEqual(try JSONDecoder().decode(LoudnessReport.self, from: data), report)
        let target = try JSONDecoder().decode(LoudnessTarget.self, from: JSONEncoder().encode(LoudnessTarget.custom(-19)))
        XCTAssertEqual(target, .custom(-19))
    }

    func testExportSettingsKeepTheirLoudnessTarget() throws {
        let plain = ExportSettings()
        XCTAssertNil(plain.loudnessTarget)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as! [String: Any]
        XCTAssertNil(json["loudnessTarget"])
        let set = ExportSettings(loudnessTarget: .podcast)
        XCTAssertEqual(try JSONDecoder().decode(ExportSettings.self, from: JSONEncoder().encode(set)), set)
        json["loudnessTarget"] = nil
        XCTAssertEqual(try JSONDecoder().decode(ExportSettings.self, from: JSONSerialization.data(withJSONObject: json)), plain)
        let audio = AudioExportSettings(loudnessTarget: .broadcast)
        XCTAssertEqual(try JSONDecoder().decode(AudioExportSettings.self, from: JSONEncoder().encode(audio)), audio)
    }
}

final class LimiterTests: XCTestCase {
    func testKeepsTheTruePeakUnderTheCeiling() {
        // Speech-like: a loud tone with inter-sample peaks plus bursts, pushed 12 dB over full scale.
        var input = sine([(0.5, -3)], frequency: 11_000, phase: 0.3)
        var noise = Noise(state: 7)
        for i in stride(from: 0, to: input.count, by: 2) where (i / 4800) % 3 == 0 {
            let v = noise.next() * 0.8
            input[i] += v; input[i + 1] -= v
        }
        let limiter = TruePeakLimiter(sampleRate: 48_000, channels: 2)
        let out = limiter.processWhole(input, gain: Float(Mixer.gain(decibels: 12)))
        XCTAssertEqual(out.count, input.count)
        let tp = meter(out).truePeak
        XCTAssertLessThanOrEqual(tp, -1.0 + 0.05)
        XCTAssertGreaterThan(tp, -2.5, "not limited far more than needed")
        XCTAssertLessThan(limiter.deepestGain, 0.5)
    }

    func testQuietSoundPassesUnchangedAndOnTime() {
        let input = sine([(0.3, -12)], frequency: 440)
        let limiter = TruePeakLimiter(sampleRate: 48_000, channels: 2)
        XCTAssertGreaterThan(limiter.latency, 200)
        let out = limiter.processWhole(input)
        for i in 0..<input.count { XCTAssertEqual(out[i], input[i], accuracy: 1e-6) }
        // With gain: just louder.
        let louder = TruePeakLimiter(sampleRate: 48_000, channels: 2).processWhole(input, gain: 2)
        XCTAssertEqual(louder[5000], input[5000] * 2, accuracy: 1e-6)
    }

    func testResetForgetsTheSound() {
        let limiter = TruePeakLimiter(sampleRate: 48_000, channels: 1)
        _ = limiter.processWhole([Float](repeating: 1, count: 2000))
        limiter.reset()
        XCTAssertEqual(limiter.deepestGain, 1)
        let out = limiter.processWhole([Float](repeating: 0.1, count: 2000))
        XCTAssertEqual(out[1500], 0.1, accuracy: 1e-6)
    }
}

final class DenoiseTests: XCTestCase {
    func testFFTRoundTripAndBins() {
        let fft = RadixTwoFFT(size: 64)
        XCTAssertEqual(RadixTwoFFT(size: 100).size, 128)
        var x = (0..<64).map { Float(sin(2 * Double.pi * 5 * Double($0) / 64)) + 0.25 }
        var re = [Float](repeating: 0, count: 33), im = re, back = [Float](repeating: 0, count: 64)
        fft.forward(&x, re: &re, im: &im)
        XCTAssertEqual(re[0], 16, accuracy: 1e-4)            // DC 0.25 × 64
        XCTAssertEqual(im[5], -32, accuracy: 1e-3)           // a sine of amplitude 1: −i·N/2
        XCTAssertEqual(abs(re[7]) + abs(im[7]), 0, accuracy: 1e-3)
        fft.inverse(re: &re, im: &im, output: &back)
        for i in 0..<64 { XCTAssertEqual(back[i], x[i], accuracy: 1e-5) }
    }

    func testFrameSizes() {
        XCTAssertEqual(SpectralFrames.size(sampleRate: 48_000), 1024)
        XCTAssertEqual(SpectralFrames.size(sampleRate: 44_100), 1024)
        XCTAssertEqual(SpectralFrames.size(sampleRate: 96_000), 2048)
        XCTAssertEqual(SpectralFrames.size(sampleRate: 16_000), 512)
        // The window squared sums to 2 at a quarter hop: what the overlap-add's 0.5 makes whole.
        let w = SpectralFrames.window(size: 256)
        for i in 0..<64 {
            var sum: Float = 0
            for k in 0..<4 { let v = w[i + 64 * k]; sum += v * v }
            XCTAssertEqual(sum, 2, accuracy: 1e-5)
        }
    }

    func testAmountZeroChangesNothing() {
        var noise = Noise(state: 3)
        let input = (0..<20_000).map { _ in noise.next() * 0.3 }
        let d = SpectralDenoiser(sampleRate: 48_000, channels: 1)
        d.amount = 0
        XCTAssertEqual(d.latency, 1024)
        let out = d.processWhole(input)
        XCTAssertEqual(out.count, input.count)
        // From the second frame on (the first is faded in by the window's start).
        for i in 1024..<input.count { XCTAssertEqual(out[i], input[i], accuracy: 1e-4) }
    }

    func testTakesNoiseDownAndKeepsTheVoice() throws {
        let rate = 48_000.0
        var noise = Noise(state: 11)
        // 1 s of hiss alone, then 1 s of a 440 Hz tone over the same hiss.
        let hiss = (0..<96_000).map { _ in noise.next() * 0.03 }
        let tone = (0..<96_000).map { Float(0.3 * sin(2 * Double.pi * 440 * Double($0) / rate)) }
        let input: [Float] = (0..<96_000).map { i -> Float in hiss[i] + (i >= 48_000 ? tone[i] : 0) }

        let profile = try XCTUnwrap(NoiseProfile.learn(from: Array(input[0..<48_000]), sampleRate: rate, range: 0..<48_000))
        XCTAssertTrue(profile.isSound)
        XCTAssertEqual(profile.power.count, 513)
        let d = SpectralDenoiser(sampleRate: rate, channels: 1)
        d.setProfile(profile)
        d.amount = 1
        let out = d.processWhole(input)
        let before = rms(input[20_000..<44_000]), after = rms(out[20_000..<44_000])
        XCTAssertLessThan(20 * log10(after / before), -15, "hiss down by more than 15 dB")
        // The tone comes through: what is left matches it within 1.5 dB, and it is mostly the tone.
        let kept = rms(out[60_000..<92_000]), wanted = rms(tone[60_000..<92_000])
        XCTAssertEqual(20 * log10(kept / wanted), 0, accuracy: 1.5)
        var error = 0.0
        for i in 60_000..<92_000 { error += Double((out[i] - tone[i]) * (out[i] - tone[i])) }
        XCTAssertLessThan(10 * log10(error / 32_000) - 20 * log10(wanted), -20)

        // Without a profile it finds the hiss by itself in the quiet second.
        let auto = SpectralDenoiser(sampleRate: rate, channels: 1)
        auto.amount = 1
        let found = auto.processWhole(input)
        XCTAssertLessThan(20 * log10(rms(found[30_000..<46_000]) / rms(input[30_000..<46_000])), -15)
        XCTAssertEqual(20 * log10(rms(found[60_000..<92_000]) / wanted), 0, accuracy: 1)
    }

    func testLearningPicksTheQuietestFrames() throws {
        let rate = 16_000.0
        var noise = Noise(state: 5)
        let loud: [Float] = (0..<16_000).map { i -> Float in Float(0.5 * sin(2 * Double.pi * 1000 * Double(i) / rate)) + noise.next() * 0.01 }
        let quiet = (0..<16_000).map { _ in noise.next() * 0.01 }
        let silence = [Float](repeating: 0, count: 8000)
        let profile = try XCTUnwrap(NoiseProfile.learn(from: silence + loud + quiet, sampleRate: rate))
        XCTAssertEqual(profile.frameSize, 512)
        // No tone in the profile: the bin at 1 kHz is about as low as its neighbours.
        let bin = 32   // 1000 Hz / (16000 / 512)
        XCTAssertLessThan(profile.power[bin], profile.power[bin + 40] * 10)
        XCTAssertGreaterThan(profile.power[bin], 0, "digital silence was left out")
        XCTAssertNil(NoiseProfile.learn(from: silence, sampleRate: rate))
        XCTAssertNil(NoiseProfile.learn(from: [0.1, 0.2], sampleRate: rate))
        // Another frame size: twice the length, twice the power per bin.
        let wider = profile.power(frameSize: 1024, sampleRate: rate)
        XCTAssertEqual(wider.count, 513)
        XCTAssertEqual(wider[80], profile.power[40] * 2, accuracy: profile.power[40] * 0.01)
        XCTAssertEqual(profile.power(frameSize: 512, sampleRate: rate), profile.power)
        XCTAssertFalse(NoiseProfile(sampleRate: rate, frameSize: 500, power: []).isSound)
    }
}

final class DeEssHumTests: XCTestCase {
    private func run(_ process: (UnsafePointer<UnsafeMutablePointer<Float>>, Int, Int) -> Void, _ input: [Float]) -> [Float] {
        var data = input
        let pointers = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 1)
        defer { pointers.deallocate() }
        data.withUnsafeMutableBufferPointer { b in
            pointers[0] = b.baseAddress!
            process(pointers, 1, b.count)
        }
        return data
    }

    func testHumGoesAndMusicStays() {
        let rate = 48_000.0
        let hum = (0..<96_000).map { i -> Float in
            let t = Double(i) / rate
            let a: Double = 0.2 * sin(2 * Double.pi * 50 * t)
            let b: Double = 0.1 * sin(2 * Double.pi * 100 * t)
            let c: Double = 0.05 * sin(2 * Double.pi * 150 * t)
            return Float(a + b + c)
        }
        let music = sine([(2, -12)], frequency: 1000, channels: 1)
        let d = DeHummer(sampleRate: rate, channels: 1)
        d.set(frequency: 50, harmonics: 4, amount: 1)
        let out = run(d.process, hum)
        XCTAssertLessThan(20 * log10(rms(out[48_000...]) / rms(hum[48_000...])), -30)
        d.reset()
        let kept = run(d.process, music)
        XCTAssertEqual(20 * log10(rms(kept[48_000...]) / rms(music[48_000...])), 0, accuracy: 0.5)
        // Amount 0 leaves it alone.
        let off = DeHummer(sampleRate: rate, channels: 1)
        off.set(frequency: 60, harmonics: 8, amount: 0)
        XCTAssertEqual(run(off.process, hum), hum)
        XCTAssertEqual(DeHummer.frequencies(base: 60, harmonics: 8, sampleRate: 1000), [60, 120, 180, 240, 300, 360, 420])
    }

    func testEssesComeDownAndTheRestStays() {
        let rate = 48_000.0
        let ess = sine([(0.5, -6)], frequency: 7000, channels: 1)
        let voice = sine([(0.5, -6)], frequency: 300, channels: 1)
        let d = DeEsser(sampleRate: rate, channels: 1)
        d.set(frequency: 6000, threshold: -30, range: 12)
        let out = run(d.process, ess)
        XCTAssertLessThan(20 * log10(rms(out[12_000...]) / rms(ess[12_000...])), -6)
        XCTAssertEqual(d.lastReduction, 12, accuracy: 0.01)
        d.reset()
        let low = run(d.process, voice)
        XCTAssertEqual(20 * log10(rms(low[12_000...]) / rms(voice[12_000...])), 0, accuracy: 0.2)
        // Under the threshold nothing changes at all.
        let soft = DeEsser(sampleRate: rate, channels: 1)
        soft.set(frequency: 6000, threshold: 0, range: 12)
        XCTAssertEqual(run(soft.process, ess), ess)
    }

    func testNewEffectKinds() throws {
        XCTAssertEqual(AudioEffect(kind: .denoise).value("amount", at: .zero), 0.6)
        XCTAssertEqual(AudioEffectKind.deEss.parameter("frequency")?.unit, "Hz")
        XCTAssertEqual(AudioEffectKind.deHum.parameter("frequency")?.range, 45...65)
        XCTAssertEqual(AudioEffectKind.deHum.title, "Hum removal")

        var (p, _, song, _, _, a1) = makeProject()
        let clip = try p.append(media: song, toTrack: a1)
        let denoise = try p.addAudioEffect(.denoise, to: clip.id)
        let hum = try p.addAudioEffect(.deHum, to: clip.id)
        let profile = NoiseProfile(sampleRate: 48_000, frameSize: 8, power: [1, 2, 3, 4, 5])
        try p.setNoiseProfile(profile, of: denoise.id, in: clip.id)
        XCTAssertEqual(p.clip(clip.id)?.audioEffects.first?.noiseProfile, profile)
        XCTAssertThrowsError(try p.setNoiseProfile(profile, of: hum.id, in: clip.id))
        XCTAssertThrowsError(try p.setNoiseProfile(NoiseProfile(sampleRate: 48_000, frameSize: 8, power: [1]),
                                                   of: denoise.id, in: clip.id))
        XCTAssertTrue(p.problems().isEmpty)
        let reopened = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(reopened, p)
        try p.setNoiseProfile(nil, of: denoise.id, in: clip.id)
        XCTAssertNil(p.clip(clip.id)?.audioEffects.first?.noiseProfile)
    }
}

final class MixerTests: XCTestCase {
    func testSoloAndMute() throws {
        var (p, _, _, _, v1, a1) = makeProject()
        let a2 = p.addTrack(.audio)
        let tracks = { (id: UUID) in p.track(id)! }
        XCTAssertFalse(p.hasSolo)
        XCTAssertTrue([v1, a1, a2].allSatisfy { p.isAudible(tracks($0)) })
        try p.setTrackSolo(a1, true)
        XCTAssertTrue(p.hasSolo)
        XCTAssertTrue(p.isAudible(tracks(a1)))
        XCTAssertFalse(p.isAudible(tracks(a2)))
        XCTAssertFalse(p.isAudible(tracks(v1)))
        XCTAssertEqual(p.mixGain(of: tracks(a2)), 0)
        // Two soloed: both heard.
        try p.setTrackSolo(a2, true)
        XCTAssertTrue(p.isAudible(tracks(a2)))
        // Exclusive: only this one.
        try p.setTrackSolo(v1, true, exclusive: true)
        XCTAssertEqual(p.tracks.filter(\.solo).map(\.id), [v1])
        // Muted beats soloed.
        try p.setTrackMuted(v1, true)
        XCTAssertFalse(p.isAudible(tracks(v1)))
        XCTAssertFalse(p.isAudible(tracks(a1)))
        try p.setTrackSolo(v1, false)
        XCTAssertFalse(p.hasSolo)
        XCTAssertTrue(p.isAudible(tracks(a1)))
        XCTAssertThrowsError(try p.setTrackSolo(UUID(), true))
        XCTAssertTrue(p.problems().isEmpty)
    }

    func testFadersPanAndMaster() throws {
        var (p, _, _, _, _, a1) = makeProject()
        try p.setTrackVolume(a1, to: 0.5)
        try p.setMasterVolume(2)
        XCTAssertEqual(p.mixGain(of: p.track(a1)!), 1)
        try p.setTrackVolume(a1, to: 9)
        XCTAssertEqual(p.track(a1)?.volume, 4)
        XCTAssertThrowsError(try p.setTrackVolume(a1, to: .nan))
        XCTAssertThrowsError(try p.setMasterVolume(.infinity))
        try p.setTrackPan(a1, to: -3)
        XCTAssertEqual(p.track(a1)?.pan, -1)
        // Locked tracks still mix.
        p.tracks[1].locked = true
        try p.setTrackPan(a1, to: 0.5)
        XCTAssertEqual(p.track(a1)?.pan, 0.5)
        XCTAssertTrue(p.problems().isEmpty)
        p.tracks[1].pan = 2
        XCTAssertFalse(p.problems().isEmpty)

        let centre = Mixer.panGains(0)
        XCTAssertEqual(centre.left, 1); XCTAssertEqual(centre.right, 1)
        let right = Mixer.panGains(1)
        XCTAssertEqual(right.left, 0, accuracy: 1e-12); XCTAssertEqual(right.right, 1)
        let half = Mixer.panGains(-0.5)
        XCTAssertEqual(half.right, cos(.pi / 4), accuracy: 1e-12); XCTAssertEqual(half.left, 1)
        XCTAssertEqual(Mixer.panGains(.nan).left, 1)
        XCTAssertEqual(Mixer.decibels(Mixer.gain(decibels: -6)), -6, accuracy: 1e-9)
    }

    func testOldProjectsOpenWithTheMixerAtRest() throws {
        var (p, _, _, _, _, a1) = makeProject()
        try p.setTrackVolume(a1, to: 0.25)
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        XCTAssertNotNil(json["masterVolume"])
        json["masterVolume"] = nil
        json["tracks"] = (json["tracks"] as! [[String: Any]]).map { t in
            var t = t
            for key in ["volume", "pan", "solo"] { XCTAssertNotNil(t[key]); t[key] = nil }
            return t
        }
        let old = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.masterVolume, 1)
        XCTAssertEqual(old.track(a1)?.volume, 1)
        XCTAssertEqual(old.track(a1)?.pan, 0)
        XCTAssertEqual(old.track(a1)?.solo, false)
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
    }

    func testClipGainForNormalising() throws {
        var (p, video, song, _, v1, a1) = makeProject()
        let clip = try p.append(media: song, toTrack: a1)
        XCTAssertEqual(try p.changeClipGain(clip.id, by: -6), -6, accuracy: 1e-9)
        XCTAssertEqual(p.clip(clip.id)!.volume, Mixer.gain(decibels: -6), accuracy: 1e-9)
        // Keyframes move with it, and the loudest point stops it at +12 dB.
        p.tracks[1].clips[0].keyframes.volume = [Keyframe(time: .zero, value: 1), Keyframe(time: s(1), value: 2)]
        let got = try p.changeClipGain(clip.id, by: 12)
        XCTAssertEqual(got, 6.02, accuracy: 0.01)
        XCTAssertEqual(p.clip(clip.id)!.keyframes.volume.map(\.value), [2, 4])
        XCTAssertTrue(p.problems().isEmpty)
        XCTAssertThrowsError(try p.changeClipGain(clip.id, by: .nan))
        p.tracks[1].locked = true
        XCTAssertThrowsError(try p.changeClipGain(clip.id, by: 1))
        p.tracks[1].locked = false
        // A video's picture with linked sound: the sound clip plays it.
        let picture = try p.append(media: video, toTrack: v1)
        let sound = try XCTUnwrap(p.soundClip(for: picture.id))
        XCTAssertNotEqual(sound.id, picture.id)
        XCTAssertEqual(sound.mediaID, video)
        XCTAssertEqual(p.soundClip(for: clip.id)?.id, clip.id)
        XCTAssertNil(p.soundClip(for: UUID()))
    }

    func testCompoundClipsPlayThroughTheirTracksMixer() throws {
        var (p, _, song, _, _, a1) = makeProject()
        let clip = try p.append(media: song, toTrack: a1)
        let compound = try p.nest(clipIDs: [clip.id])
        XCTAssertTrue(p.isCompoundClip(p.clip(compound)!))
        try p.setTrackVolume(a1, to: 0.5)
        try p.setTrackPan(a1, to: 0.3)
        try p.setTrackSolo(a1, true)
        let flat = p.flattenedForPlayback()
        let inner = try XCTUnwrap(flat.audioTracks.first { $0.clips.contains { $0.mediaID == song } })
        XCTAssertEqual(inner.volume, 0.5)
        XCTAssertEqual(inner.pan, 0.3)
        XCTAssertTrue(flat.isAudible(inner))
        XCTAssertEqual(flat.mixGain(of: inner), 0.5)
    }
}
