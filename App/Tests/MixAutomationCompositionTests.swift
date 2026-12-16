import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class MixAutomationCompositionTests: XCTestCase {
    func testClipCurveKeepsSeparateHeadroomForTheOutputAndPreFaderSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("tone.m4a")
        try SampleMedia.makeTone(at: source, seconds: 2)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media", isDirectory: true))
        let item = try await library.importFile(at: source)
        var direct = Project(name: "Clip ramp")
        direct.media.append(item)
        await library.open(direct.media)
        let track = try XCTUnwrap(direct.audioTracks.first?.id)
        let clip = try direct.insert(media: item.id, inTrack: track, at: .zero)
        try direct.setKeyframe(.volume, of: clip.id, at: .zero, value: 0.75, easing: .easeInOut)
        try direct.setKeyframe(.volume, of: clip.id, at: Time(seconds: 1), value: 3)
        try direct.setTrackVolume(track, to: 0.5)
        var routed = direct
        let bus = routed.addSubmix()
        _ = try routed.addSend(from: track, to: bus.id, level: 0.125, preFader: true)

        func peak(_ project: Project, at time: Double) throws -> Double {
            let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
            // Only the direct output goes over unity. The send's peak is 0.375.
            XCTAssertEqual(built.audioMix.inputParameters.filter { $0.audioTapProcessor != nil }.count, 1)
            let range = TimeRange(start: Time(seconds: time), duration: Time(seconds: 0.1))
            let report = try LoudnessAnalyzer.measure(built, range: range, progress: { _ in }, isCancelled: { false })
            return try XCTUnwrap(report.samplePeak)
        }
        for time in [0.2, 1.2] {
            let added = try peak(routed, at: time) - peak(direct, at: time)
            XCTAssertEqual(added, Mixer.decibels(0.625 / 0.5), accuracy: 0.2)
        }
    }

    func testPreviewAndExportBothRenderAnAutomatedFadeThroughTheTap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("tone.m4a")
        try SampleMedia.makeTone(at: source, seconds: 2)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media", isDirectory: true))
        let item = try await library.importFile(at: source)
        var project = Project(name: "Mix automation")
        project.media.append(item)
        await library.open(project.media)
        let track = try XCTUnwrap(project.audioTracks.first?.id)
        try project.insert(media: item.id, inTrack: track, at: .zero)
        let plain = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: nil))
        XCTAssertEqual(plain.audioMix.inputParameters.count, 1)
        XCTAssertNil(plain.audioMix.inputParameters.first?.audioTapProcessor)

        try project.setMixAutomation([(.zero, 1), (Time(seconds: 1), 0)], parameter: .volume, strip: .track(track))
        for preview in [true, false] {
            // Each measurement owns a fresh set of stateful taps. Only the preview
            // has strip meters, so export must request a tap from automation alone.
            func peak(at seconds: Double) throws -> Double {
                let built = try XCTUnwrap(CompositionBuilder.build(
                    project, library: library, filler: nil,
                    media: preview ? MediaResolver.originals(library) : nil,
                    meters: preview ? AudioMeterBus() : nil))
                XCTAssertEqual(built.audioMix.inputParameters.count, 1)
                XCTAssertNotNil(built.audioMix.inputParameters.first?.audioTapProcessor)
                let range = TimeRange(start: Time(seconds: seconds), duration: Time(seconds: 0.1))
                let report = try LoudnessAnalyzer.measure(built, range: range, progress: { _ in }, isCancelled: { false })
                XCTAssertGreaterThan(report.seconds, 0.08)
                return report.samplePeak ?? -.infinity
            }
            let early = try peak(at: 0.1)
            let middle = try peak(at: 0.55)
            let silent = try peak(at: 1.2)
            XCTAssertGreaterThan(early, -20)
            // At the beginnings of these windows gain is 0.90 and 0.45.
            XCTAssertEqual(middle - early, Mixer.decibels(0.5), accuracy: 1)
            XCTAssertLessThan(silent, -70)
        }
    }
}
