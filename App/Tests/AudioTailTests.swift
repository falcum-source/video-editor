import EditorCore
import XCTest
@testable import Editor

final class AudioTailTests: XCTestCase {
    private func echo(_ milliseconds: Double) -> AudioEffect {
        var effect = AudioEffect(kind: .delay)
        effect.parameters["time"] = Animatable(value: milliseconds)
        effect.parameters["feedback"] = Animatable(value: 0)
        effect.parameters["mix"] = Animatable(value: 1)
        return effect
    }

    private func render(_ renderer: AudioLaneRenderer, _ samples: [Float], from start: Time = .zero,
                        block: Int = 256) -> [Float] {
        let step = Double(Time.perSecond) / renderer.format.sampleRate
        var left = samples, right = samples.map { -$0 / 2 }
        left.withUnsafeMutableBufferPointer { a in
            right.withUnsafeMutableBufferPointer { b in
                for i in stride(from: 0, to: a.count, by: block) {
                    renderer.render([a.baseAddress! + i, b.baseAddress! + i], count: 2,
                                    frames: min(block, a.count - i),
                                    start: start + Time(flicks: Int64((Double(i) * step).rounded())),
                                    flicksPerSample: step)
                }
            }
        }
        XCTAssertTrue(left.allSatisfy(\.isFinite))
        XCTAssertTrue(right.allSatisfy(\.isFinite))
        return left
    }

    func testImpulseArrivesAtConfiguredEchoTimeAfterASeek() {
        for rate in [44_100, 48_000, 96_000] {
            let format = AudioFormat(sampleRate: Double(rate), channels: 2, maxFrames: 512)
            var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 1))
            clip.audioEffects = [echo(35)]
            var lane = AudioLaneProgram()
            lane.add(clip)
            let renderer = AudioLaneRenderer(lane, format: format)
            var impulse = [Float](repeating: 0, count: 4096)
            impulse[0] = 1
            let position = Double(rate * 35) / 1000
            var expected = [Float](repeating: 0, count: impulse.count)
            let weight = Float(position - floor(position))
            expected[Int(position)] = 1 - weight
            expected[Int(position) + 1] = weight
            for block in [127, 256, 511] {
                renderer.reset()
                let samples = render(renderer, impulse, from: Time(seconds: 0.1), block: block)
                XCTAssertTrue(zip(expected, samples).allSatisfy { abs($0 - $1) < 0.00001 }, "\(rate) Hz, \(block)")
            }
        }
    }

    func testStackedEchoesAndMixerInsertDoNotShareHistory() {
        let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 512)
        var lane = AudioLaneProgram()
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 1))
        clip.audioEffects = [echo(15), echo(30)]
        lane.add(clip)
        lane.stages = [.init(effects: [echo(55)], gain: 1, pan: 0)]
        var impulse = [Float](repeating: 0, count: 6_000)
        impulse[0] = 1
        let out = render(AudioLaneRenderer(lane, format: format), impulse, block: 503)
        XCTAssertEqual(out[4800], 1, accuracy: 0.00001)
        XCTAssertEqual(out.filter { abs($0) > 0.00001 }.count, 1)
    }

    func testEveryTimeEffectStartsFreshAtAnUnrelatedCutAndOnReplay() {
        let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 512)
        let span = Time(seconds: 0.25)
        let tone = (0..<12_000).map { Float(sin(Double($0) / 27)) }
        var pitch = AudioEffect(kind: .pitch)
        pitch.parameters["semitones"] = Animatable(value: -7)
        var room = AudioEffect(kind: .reverb)
        room.parameters["mix"] = Animatable(value: 0.8)
        for effects in [[echo(35)], [pitch], [room], [echo(20), pitch, room, echo(55)]] {
            var first = Clip(mediaID: UUID(), start: .zero, duration: span)
            first.audioEffects = effects.map { $0.kind == .delay ? echo(7) : $0 }
            var second = Clip(mediaID: UUID(), start: span, duration: span)
            second.audioEffects = effects
            var mixed = AudioLaneProgram(), alone = AudioLaneProgram()
            mixed.add(first)
            mixed.add(second)
            alone.add(second)
            let expected = render(AudioLaneRenderer(alone, format: format), tone, from: span)
            let reused = AudioLaneRenderer(mixed, format: format)
            let actual = render(reused, tone + tone, block: 391)
            XCTAssertTrue(zip(actual.dropFirst(tone.count), expected).allSatisfy { abs($0 - $1) < 0.00001 })
            reused.reset()
            XCTAssertEqual(render(reused, tone, from: span), expected)
        }
    }

    func testCuttingAnUnchangedRecordingDoesNotChopOffAnEcho() {
        let format = AudioFormat(sampleRate: 48_000, channels: 2, maxFrames: 256)
        let span = Time(seconds: 0.1)
        var first = Clip(mediaID: UUID(), start: .zero, duration: span)
        first.audioEffects = [echo(35)]
        var second = Clip(mediaID: first.mediaID, start: span, duration: span, sourceStart: span)
        second.audioEffects = [echo(35)]
        var impulse = [Float](repeating: 0, count: 9600)
        impulse[4799] = 1
        for stream in [0, 1] {
            var lane = AudioLaneProgram()
            lane.add(first)
            lane.add(second, stream: stream)
            let out = render(AudioLaneRenderer(lane, format: format), impulse)
            XCTAssertEqual(out[6479], stream == 0 ? 1 : 0, accuracy: 0.00001)
        }
    }
}
