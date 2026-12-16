import EditorCore
import XCTest
@testable import Editor

final class ComparisonRequestTests: XCTestCase {
    private let rate = FrameRate.ntsc30

    private func fixture() -> Project {
        let settings = ProjectSettings(width: 2160, height: 3840, frameRate: rate)
        var project = Project(name: "Before", settings: settings)
        let item = MediaItem(name: "Replay", kind: .video, fileName: "test.mov", duration: Time(seconds: 60))
        var clip = Clip(mediaID: item.id, start: rate.time(ofFrame: 120), duration: rate.time(ofFrame: 180),
                        sourceStart: rate.time(ofFrame: 600), opacity: 0.4, fadeIn: rate.frame)
        clip.effects = [Effect(kind: .crop)]
        clip.masks = [Mask(shape: .ellipse)]
        clip.transform.scale = 2
        clip.color = ColorAdjustment(lut: .builtIn(.blackAndWhite, intensity: 1))
        clip.reversed = true
        clip.speedRamp = [SpeedKey(time: .zero, speed: 0.5), SpeedKey(time: clip.duration, speed: 2)]
        project.media = [item]
        project.tracks[0].clips = [clip]
        return project
    }

    private func request(_ p: Project, source: ComparisonSource, revision: MediaFileIdentity) -> ComparisonRequest {
        let clip = p.tracks[0].clips[0]
        return ComparisonRequest(source: source, projectID: p.id, path: [], settings: p.settings, clip: clip,
                                 item: p.media[0], time: clip.start + rate.time(ofFrame: 51),
                                 url: URL(fileURLWithPath: #filePath), revision: revision, load: nil, reverseLoad: nil)
    }

    func testWithoutColourKeepsMixedSequenceToneMappingWhenIsolated() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1]).write(to: file)
        let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(file))
        for transfer in [TransferFunction.hlg, .pq] {
            var p = Project(name: "Mixed")
            let track = p.videoTracks[0].id
            for t in [transfer, transfer == .hlg ? .pq : .hlg] {
                var item = MediaItem(name: t.rawValue, kind: .video, fileName: t.rawValue + ".mov",
                                     duration: Time(seconds: 3), width: 1920, height: 1080, frameRate: .fps30)
                item.color = MediaColorInfo(transfer: t, primaries: .rec2020, bitDepth: 10)
                p.media.append(item)
                _ = try p.insert(media: item.id, inTrack: track, at: p.duration)
            }
            p.tracks[0].clips[0].effects = [Effect(kind: .radiantGlow)]
            let automatic = request(p, source: .withoutColour, revision: revision)
            XCTAssertEqual(automatic.displayPipeline(for: automatic.isolated()), .sdr)
            for manual in [HDRToneMapping.natural, .clip, .highlights] {
                p.tracks[0].clips[1].toneMapping = manual
                XCTAssertTrue(p.problems().isEmpty)
                var before = request(p, source: .withoutColour, revision: revision)
                before.programToneMapsHDR = p.colorPipeline() == .sdrToneMapped
                XCTAssertNotEqual(before, automatic)
                let isolated = before.isolated()
                XCTAssertEqual(isolated.colorPipeline(), .sdr)
                XCTAssertEqual(isolated.tracks[0].clips[0].effects, before.clip.effects)
                XCTAssertEqual(before.displayPipeline(for: isolated), .sdrToneMapped)
                let export = try ExportSettings(codec: .hevc, dynamicRange: .sdr).resolved(for: p)
                XCTAssertEqual(before.displayPipeline(for: isolated), export.colorPipeline(for: p))
                var original = request(p, source: .original, revision: revision)
                original.programToneMapsHDR = true
                XCTAssertEqual(original.displayPipeline(for: original.isolated()), .sdr)
            }
        }
    }

    func testSelectedPictureUsesDisplayedFrameAndHalfOpenBounds() throws {
        var p = fixture()
        let clip = p.tracks[0].clips[0]
        func available(at time: Time) -> Time? {
            ComparisonRequest.target(p, selection: clip.id, at: time)?.2
        }
        XCTAssertNil(available(at: clip.start - rate.frame))
        XCTAssertEqual(available(at: clip.start + Time(flicks: 5)), clip.start)
        XCTAssertEqual(available(at: clip.end - rate.frame), clip.end - rate.frame)
        XCTAssertNil(available(at: clip.end))
        XCTAssertNil(ComparisonRequest.target(p, selection: nil, at: clip.start))
        p.tracks[0].locked = true
        XCTAssertEqual(available(at: clip.start), clip.start)
        p.tracks[0].hidden = true
        XCTAssertNil(available(at: clip.start))
        p.tracks[0].hidden = false
        p.tracks[0].clips[0].isEnabled = false
        XCTAssertNil(available(at: clip.start))
        p.tracks[0].clips[0].isEnabled = true
        p.tracks[0].kind = .audio
        XCTAssertNil(available(at: clip.start))
    }

    func testPausingWithinCutUsesTheDisplayedFrameForReverseAndRamp() throws {
        for frameRate in [FrameRate.fps30, .fps60, .ntsc30, FrameRate(60_000, 1001)] {
            var p = fixture()
            p.settings.frameRate = frameRate
            var first = p.tracks[0].clips[0]
            first.start = .zero
            first.duration = frameRate.time(ofFrame: 180)
            first.speedRamp = [SpeedKey(time: .zero, speed: 0.5), SpeedKey(time: first.duration, speed: 2)]
            var next = first
            next.id = UUID()
            next.reversed = false
            next.start = first.end
            p.tracks[0].clips = [first, next]
            for clip in [first, next] {
                for n in [0, 1, 57, 179] {
                    let frame = clip.start + frameRate.time(ofFrame: Int64(n))
                    for phase in [Time.zero, frameRate.frame.scaled(by: 0.7), frameRate.frame - Time(flicks: 1)] {
                        let paused = frame + phase
                        let (selected, _, picture) = try XCTUnwrap(ComparisonRequest.target(p, selection: clip.id, at: paused))
                        XCTAssertEqual(frameRate.timecode(picture), frameRate.timecode(paused))
                        XCTAssertEqual(picture, frame)
                        XCTAssertEqual(selected.sourceTime(at: picture), clip.sourceTime(at: frame))
                    }
                }
                XCTAssertNil(ComparisonRequest.target(p, selection: clip.id, at: clip.end))
                XCTAssertNil(ComparisonRequest.target(p, selection: clip.id, at: clip.start - Time(flicks: 1)))
            }
            // A project from a different clock can end partway through
            // a frame. The actual end is still an exclusive boundary.
            p.tracks[0].clips[1].duration -= Time(flicks: 1)
            XCTAssertNil(ComparisonRequest.target(p, selection: next.id, at: p.duration))
        }
    }

    func testBothModesKeepRampedReverseAndFreezeClockWhileIsolatingSelectedLayer() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1]).write(to: file)
        let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(file))
        var p = fixture()
        for freeze in [false, true] {
            p.tracks[0].clips[0].freeze = freeze
            let clip = p.tracks[0].clips[0]
            let plain = request(p, source: .withoutColour, revision: revision)
            let raw = request(p, source: .original, revision: revision)
            XCTAssertNotEqual(plain, raw)
            XCTAssertEqual(plain.size.width, 720)
            XCTAssertEqual(plain.size.height, 1280)
            for r in [plain, raw] {
                let output = r.isolated()
                let isolated = try XCTUnwrap(output.clip(clip.id))
                XCTAssertEqual(RenderPlan.videoSegments(output).first?.layers.count, 1)
                XCTAssertTrue(output.audioTracks.isEmpty)
                XCTAssertTrue(isolated.muted)
                XCTAssertEqual(isolated.sourceTime(at: r.elapsed), clip.sourceTime(at: r.time))
                XCTAssertEqual(isolated.color, .identity)
                XCTAssertEqual(isolated.effects, r.source == .original ? [] : clip.effects)
                XCTAssertEqual(isolated.masks, r.source == .original ? [] : clip.masks)
                XCTAssertEqual(isolated.transform.scale, r.source == .original ? 1 : 2)
                XCTAssertEqual(isolated.opacity, r.source == .original ? 1 : clip.opacity)
            }
            try Data([2, 3]).write(to: file, options: .atomic)
            let replaced = try XCTUnwrap(MediaFileIdentity.readOnWorker(file))
            XCTAssertNotEqual(request(p, source: .original, revision: replaced), raw)
        }
    }

    func testCancelledReadersCannotPublishOrBlockTheNextRequest() async throws {
        let lane = ComparisonLane()
        let gate = AsyncStream<Void>.makeStream()
        let first = Task {
            try await lane.run {
                for await _ in gate.stream { break }
                return 1
            }
        }
        defer { first.cancel(); gate.continuation.finish() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await lane.count == 0 {
            guard ContinuousClock.now < deadline else { return XCTFail("First request did not start") }
            await Task.yield()
        }
        let next = Task { try await lane.run { 2 } }
        defer { next.cancel() }
        while await lane.count < 2 {
            guard ContinuousClock.now < deadline else { return XCTFail("Second request did not wait") }
            await Task.yield()
        }
        next.cancel()
        do { _ = try await next.value; XCTFail("Rendered a superseded frame") }
        catch is CancellationError {}
        first.cancel()
        gate.continuation.finish()
        do { _ = try await first.value; XCTFail("Published a superseded frame") }
        catch is CancellationError {}
        let value = try await lane.run { 3 }
        XCTAssertEqual(value, 3)
        let count = await lane.count
        XCTAssertEqual(count, 0)
    }
}
