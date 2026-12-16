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
