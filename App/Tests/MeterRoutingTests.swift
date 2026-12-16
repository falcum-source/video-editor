import EditorCore
import XCTest
@testable import Editor

final class MeterRoutingTests: XCTestCase {
    func testMonoMicMeasuresLikeIdenticalLeftAndRightSamplesAcrossBlocks() {
        let bus = AudioMeterBus()
        let slot = bus.slot()
        func read(_ count: Int) -> AudioLevels {
            for var block: [Float] in [[0, -0.7, 0.15], [0.35, 0.2]] {
                block.withUnsafeMutableBufferPointer { samples in
                    let channels = Array(repeating: samples.baseAddress!, count: count)
                    bus.add(slot: slot, channels: channels, count: count, frames: samples.count, momentaryPower: 0.25)
                }
            }
            return bus.take().master
        }
        let mono = read(1)
        XCTAssertEqual(mono, read(2))
        XCTAssertEqual(mono.channels[0].peak, Mixer.decibels(0.7), accuracy: 1e-5)
        XCTAssertEqual(mono.channels[1].rms, Mixer.decibels(sqrt(0.675 / 5)), accuracy: 1e-5)
    }

    func testLiveDragBuildsCannotMoveAnActiveTapToAnotherStrip() throws {
        let bus = AudioMeterBus()
        let mic = MixStrip.track(UUID()), game = MixStrip.track(UUID())
        let original = bus.slot(for: mic)
        // 32 updates of a four-track preview, two slots per track.
        let pending = (0..<256).map { _ in bus.slot(for: game) }
        var sample: Float = 0.5
        withUnsafeMutablePointer(to: &sample) {
            bus.add(slot: original, channels: [$0], count: 1, frames: 1, momentaryPower: 0)
        }
        let reading = withExtendedLifetime((original, pending)) { bus.take() }
        XCTAssertEqual(try XCTUnwrap(reading.strips[mic]).channels[0].peak, -6.0206, accuracy: 0.001)
        XCTAssertNil(reading.strips[game])
        XCTAssertEqual(reading.master, .silent)
        XCTAssertTrue(bus.take().strips.isEmpty)
    }

    func testMultipleLanesOnOneStripAddOnceAndMasterIsSeparate() throws {
        let bus = AudioMeterBus()
        let strip = MixStrip.submix(UUID())
        let lanes = [bus.slot(for: strip), bus.slot(for: strip)]
        let master = bus.slot()
        var sample: Float = 0.25
        withUnsafeMutablePointer(to: &sample) { pointer in
            for lane in lanes + [master] {
                bus.add(slot: lane, channels: [pointer], count: 1, frames: 1, momentaryPower: 0)
            }
        }
        let reading = withExtendedLifetime((lanes, master)) { bus.take() }
        let level = try XCTUnwrap(reading.strips[strip])
        XCTAssertEqual(level.channels[0].peak, -6.0206, accuracy: 0.001)
        XCTAssertEqual(level.channels[1].rms, -9.0309, accuracy: 0.001)
        XCTAssertEqual(reading.master.channels[0].peak, -12.0412, accuracy: 0.001)
    }

    func testDiscardedTapCannotLeaveAReadingOnNewMix() {
        let bus = AudioMeterBus()
        func send() {
            var sample: Float = 1
            let discarded = bus.slot()
            withUnsafeMutablePointer(to: &sample) {
                bus.add(slot: discarded, channels: [$0], count: 1, frames: 1, momentaryPower: 0)
            }
        }
        send()
        XCTAssertEqual(bus.take().master, .silent)
    }
}
