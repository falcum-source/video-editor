import EditorCore
import XCTest
@testable import Editor

final class VoiceCutTests: XCTestCase {
    private let cut = Time(seconds: 0.25)

    // Voiced harmonics, changing pitch and level, including sound on both sides of the edit.
    private func phrase(_ rate: Int) -> [Float] {
        (0..<(rate / 2)).map { i in
            let t = Double(i) / Double(rate)
            let phase = Double.pi * 2 * t * (137 + 11 * t)
            let tone = sin(phase) + 0.5 * sin(phase * 3) + 0.25 * sin(phase * 9)
            return Float((0.2 + 0.08 * cos(13 * t)) * tone)
        }
    }

    private func render(_ renderer: AudioLaneRenderer, _ input: [Float], from start: Time = .zero) -> [Float] {
        let step = Double(Time.perSecond) / renderer.format.sampleRate
        let block = renderer.format.maxFrames
        var output = input
        output.withUnsafeMutableBufferPointer { data in
            // Keep the tap's original block boundaries after a cut inside a
            // block. Strength glides in substeps within each delivered buffer.
            let offset = Int((Double(start.flicks) / step).rounded())
            var i = 0
            while i < data.count {
                let frames = min(block - (offset + i) % block, data.count - i)
                renderer.render([data.baseAddress! + i], count: 1, frames: frames,
                                start: start + Time(flicks: Int64((Double(i) * step).rounded())), flicksPerSample: step)
                i += frames
            }
        }
        return output
    }

    private func strengthChange(from a: Double, to b: Double) -> AudioEffect {
        var voice = AudioEffect(voiceMic: .headset, strength: a)
        voice.parameters["strength"] = Animatable(value: a, keyframes: [
            Keyframe(time: .zero, value: a, easing: .hold), Keyframe(time: cut, value: b)
        ])
        return voice
    }

    func testStrengthEditOnSameRecordingSoundsLikeAnUncutStrengthKey() {
        var first = Clip(mediaID: UUID(), start: .zero, duration: cut)
        var second = Clip(mediaID: first.mediaID, start: cut, duration: cut, sourceStart: cut)
        first.audioEffects = [AudioEffect(voiceMic: .headset, strength: 0.35)]
        second.audioEffects = [AudioEffect(voiceMic: .headset, strength: 0.85)]
        var slices = AudioLaneProgram(), whole = AudioLaneProgram()
        slices.add(first)
        slices.add(second)
        XCTAssertEqual(slices.pieces.count, 2)
        first.duration = cut + cut
        first.audioEffects = [strengthChange(from: 0.35, to: 0.85)]
        whole.add(first)
        for rate in [44_100, 48_000, 96_000] {
            let input = phrase(rate)
            let split = rate / 4
            for block in [127, 512] {
                let format = AudioFormat(sampleRate: Double(rate), channels: 1, maxFrames: block)
                let reference = AudioLaneRenderer(whole, format: format)
                // Apply the held key at exactly the same sample as the physical cut.
                _ = render(reference, Array(input[..<split]))
                let expected = render(reference, Array(input[split...]), from: cut)
                let output = render(AudioLaneRenderer(slices, format: format), input)
                let error = zip(expected, output.dropFirst(split)).map { abs($0 - $1) }.max() ?? 1
                XCTAssertLessThan(error, 0.00001, "\(rate) Hz, \(block) frames")
            }
        }
    }

    func testOneFrameVoiceAndMoodMovesInsideOneBufferMatchSeparateBuffers() {
        let rate = 48_000
        let format = AudioFormat(sampleRate: Double(rate), channels: 1, maxFrames: 4096)
        let input = Array(phrase(rate).prefix(format.maxFrames))
        let frame = rate / 60
        func at(_ sample: Int) -> Time { Time(flicks: Int64(sample) * (Time.perSecond / Int64(rate))) }
        for path in ["mixer", "clip", "reverse ramp"] {
            var clip = Clip(mediaID: UUID(), start: .zero, duration: cut, sourceStart: Time(seconds: 2))
            if path == "reverse ramp" {
                clip.reversed = true
                clip.speedRamp = [SpeedKey(time: .zero, speed: 0.5), SpeedKey(time: cut, speed: 2)]
            }
            let a = path == "mixer" ? at(frame) : clip.sourceTime(at: at(frame))
            let b = path == "mixer" ? at(frame * 2) : clip.sourceTime(at: at(frame * 2))
            // In reverse, the old value holds up to and including the sample on the key.
            let start = frame + (clip.reversed ? 1 : 0), end = start + frame
            for var effect in [AudioEffect(voiceMic: .headset, strength: 0), AudioEffect(mood: .robot)] {
                let voice = effect.kind == .enhanceVoice
                effect.parameters[voice ? "strength" : "amount"] = Animatable(value: 0, keyframes: [
                    Keyframe(time: .zero, value: 0, easing: .hold),
                    Keyframe(time: min(a, b), value: 1, easing: .hold),
                    Keyframe(time: max(a, b), value: 0)
                ])
                var lane = AudioLaneProgram()
                if path == "mixer" {
                    lane.stages = [.init(effects: [effect], gain: 1, pan: 0)]
                } else {
                    clip.audioEffects = [effect]
                    lane.add(clip)
                }
                let split = AudioLaneRenderer(lane, format: format)
                var expected = render(split, Array(input[..<start]))
                expected += render(split, Array(input[start..<end]), from: at(start))
                expected += render(split, Array(input[end...]), from: at(end))
                let delay = voice ? SpectralFrames.size(sampleRate: format.sampleRate) : 0
                XCTAssertFalse(expected.dropFirst(delay).elementsEqual(input.dropLast(delay)), path)
                let actual = render(AudioLaneRenderer(lane, format: format), input)
                XCTAssertTrue(actual.elementsEqual(expected), "\(path), \(effect.kind)")
            }
        }
    }

    func testGainChangeKeepsVoiceAndDenoiseAlignedWithAnUncutRecording() {
        let rate = 48_000
        let format = AudioFormat(sampleRate: Double(rate), channels: 1, maxFrames: 127)
        let input = phrase(rate)
        let half = input.count / 2
        for effect in [AudioEffect(voiceMic: .headset, strength: 0.7), AudioEffect(kind: .denoise)] {
            var first = Clip(mediaID: UUID(), start: .zero, duration: cut)
            first.audioEffects = [effect]
            var second = Clip(mediaID: first.mediaID, start: cut, duration: cut, sourceStart: cut)
            second.audioEffects = [effect]
            var whole = first
            whole.duration += cut
            var reference = AudioLaneProgram()
            reference.add(whole)
            for gain in [0.25, 3.0] {
                second.volume = gain
                var lane = AudioLaneProgram()
                lane.add(first)
                lane.add(second, boost: max(1, gain))
                XCTAssertEqual(lane.pieces.count, 2)
                // AVAudioMix applies gain up to unity before the tap. The tap restores the rest.
                let head = Array(input[..<half])
                let tail = input[half...].map { $0 * Float(min(1, gain)) }
                let actual = render(AudioLaneRenderer(lane, format: format), head + tail)
                let uncut = AudioLaneRenderer(reference, format: format)
                _ = render(uncut, head)
                let expected = render(uncut, input[half...].map { $0 * Float(gain) }, from: cut)
                XCTAssertTrue(expected.prefix(1024).contains { abs($0) > 0.01 })
                XCTAssertTrue(actual.dropFirst(half).elementsEqual(expected), "\(effect.kind), \(gain)")
            }
        }
    }

    func testStackedFilterMoodAndVoiceEditsMatchHeldKeysAndKeepSeparateDelayLines() {
        let format = AudioFormat(sampleRate: 48_000, channels: 1, maxFrames: 127)
        let input = phrase(48_000)
        let half = input.count / 2
        let filter = AudioEffect(kind: .highPass)
        var mood = AudioEffect(mood: .behindWall)
        mood.parameters["amount"] = Animatable(value: 0.9)
        var first = Clip(mediaID: UUID(), start: .zero, duration: cut)
        first.audioEffects = [filter, mood, AudioEffect(voiceMic: .headset, strength: 0.35)]
        var second = Clip(mediaID: first.mediaID, start: cut, duration: cut, sourceStart: cut)
        mood.parameters["amount"] = Animatable(value: 0.25)
        second.audioEffects = [filter, mood, AudioEffect(voiceMic: .headset, strength: 0.85)]

        var whole = first
        whole.duration += cut
        mood.parameters["amount"] = Animatable(value: 0.9, keyframes: [
            Keyframe(time: .zero, value: 0.9, easing: .hold), Keyframe(time: cut, value: 0.25)
        ])
        whole.audioEffects = [filter, mood, strengthChange(from: 0.35, to: 0.85)]
        var reference = AudioLaneProgram(), slices = AudioLaneProgram()
        reference.add(whole)
        slices.add(first)
        slices.add(second)
        let expected = render(AudioLaneRenderer(reference, format: format), input)
        XCTAssertTrue(render(AudioLaneRenderer(slices, format: format), input).elementsEqual(expected))

        // Adding a second copy of this mood after the cut must not reset or
        // reuse the first one's filter memory while they play together.
        let extra = AudioEffect(mood: .behindWall)
        var extraClip = second
        extraClip.audioEffects = [extra]
        var alone = AudioLaneProgram(), stacked = AudioLaneProgram()
        alone.add(extraClip)
        second.audioEffects.append(extra)
        stacked.add(first)
        stacked.add(second)
        let tail = render(AudioLaneRenderer(alone, format: format), Array(expected[half...]), from: cut)
        let actual = render(AudioLaneRenderer(stacked, format: format), input)
        XCTAssertTrue(actual.dropFirst(half).elementsEqual(tail))
    }

    func testChangedRecordingStreamProfileOrFadeCannotCarrySpeechAcrossTheCut() throws {
        let format = AudioFormat(sampleRate: 48_000, channels: 1, maxFrames: 127)
        var first = Clip(mediaID: UUID(), start: .zero, duration: cut)
        first.audioEffects = [AudioEffect(voiceMic: .headset, strength: 0.6)]
        let half = 12_000
        let input = Array(phrase(48_000).prefix(half)) + [Float](repeating: 0, count: half)
        for change in 0..<11 {
            var next = Clip(mediaID: first.mediaID, start: cut, duration: cut, sourceStart: cut)
            next.audioEffects = [AudioEffect(voiceMic: .headset, strength: 0.8)]
            var stream = 0
            switch change {
            case 0: next.mediaID = UUID()
            case 1: stream = 1
            case 2: next.sourceStart = .zero
            case 3: next.audioEffects[0].voiceMic = .phone
            case 4: next.fadeIn = Time(seconds: 0.05)
            case 5: next.volume = 0
            case 6: next.muted = true
            case 7: next.isEnabled = false
            case 8: next.keyframes.volume = [Keyframe(time: cut, value: 0)]
            case 9:
                next.volume = 0.25
                var project = Project(name: "Reviewed")
                project.media = [MediaItem(id: first.mediaID, name: "Mic", kind: .audio, fileName: "mic.wav",
                                           duration: cut + cut, hasAudio: true)]
                project.tracks[1].clips = [first, next]
                let word = TranscriptWord(text: "secret", start: cut, duration: cut)
                let transcripts = [first.mediaID: Transcript(mediaID: first.mediaID, locale: "en", words: [word])]
                let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
                let hit = try XCTUnwrap(project.censorHits(transcripts, cleanup: cleanup).first)
                try project.autoCensor(transcripts, choices: [hit.id: .mute], cleanup: cleanup, pitch: 880, level: 0)
                next = try XCTUnwrap(project.clip(next.id))
                XCTAssertEqual(next.censors?.first?.sound, .mute)
            default:
                next.audioEffects[0].noiseProfile = NoiseProfile(sampleRate: 48_000, frameSize: 1024,
                                                                  power: Array(repeating: 0.0001, count: 513))
            }
            var lane = AudioLaneProgram()
            lane.add(first)
            lane.add(next, stream: stream)
            let output = render(AudioLaneRenderer(lane, format: format), input)
            XCTAssertTrue(output.suffix(half).allSatisfy { $0 == 0 }, "Unrelated cut \(change)")
        }
    }

    func testSeekingToDryStrengthCannotInheritThePreviousWetControl() {
        let rate = 48_000
        let format = AudioFormat(sampleRate: Double(rate), channels: 1, maxFrames: 127)
        let input = phrase(rate)
        let latency = SpectralFrames.size(sampleRate: format.sampleRate)
        for mixer in [false, true] {
            var lane = AudioLaneProgram()
            let effect = strengthChange(from: 1, to: 0)
            if mixer {
                lane.stages = [.init(effects: [effect], gain: 1, pan: 0)]
            } else {
                var clip = Clip(mediaID: UUID(), start: .zero, duration: cut + cut)
                clip.audioEffects = [effect]
                lane.add(clip)
            }
            let renderer = AudioLaneRenderer(lane, format: format)
            _ = render(renderer, Array(input.prefix(rate / 4)))
            renderer.reset()
            let dry = Array(input.suffix(rate / 4))
            let output = render(renderer, dry, from: cut)
            XCTAssertTrue(output.prefix(latency).allSatisfy { $0 == 0 })
            XCTAssertTrue(output.dropFirst(latency).elementsEqual(dry.dropLast(latency)), "Mixer \(mixer)")
        }
    }

    func testFlatZeroAutomationMatchesBypassWithoutDiscardingTheEnd() {
        let format = AudioFormat(sampleRate: 48_000, channels: 1, maxFrames: 127)
        var voice = strengthChange(from: 0, to: 0)
        voice.parameters["strength"]?.value = 0.7
        var noise = AudioEffect(kind: .denoise)
        noise.parameters["amount"] = voice.parameters["strength"]
        var clip = Clip(mediaID: UUID(), start: .zero, duration: cut + cut)
        clip.audioEffects = [voice, noise]
        var lane = AudioLaneProgram()
        lane.add(clip)
        lane.stages = [.init(effects: clip.audioEffects, gain: 1, pan: 0)]
        XCTAssertFalse(lane.needsTap)
        let input = phrase(48_000)
        let output = render(AudioLaneRenderer(lane, format: format), input)
        XCTAssertTrue(output.elementsEqual(input))

        // Zero endpoints can still enclose an audible peak when a graph handle rises.
        let curve = Animatable(value: 0, keyframes: [
            Keyframe(time: .zero, value: 0, temporal: KeyframeTemporal(outgoing: .bezier, outHandle: .init(speed: 4))),
            Keyframe(time: cut, value: 0, temporal: KeyframeTemporal(incoming: .bezier))
        ])
        XCTAssertGreaterThan(curve.value(at: Time(seconds: 0.125)), 0)
        voice.parameters["strength"] = curve
        clip.audioEffects = [voice]
        lane.add(clip)
        XCTAssertTrue(lane.needsTap)
    }
}
