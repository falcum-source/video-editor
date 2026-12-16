import AVFoundation
import CoreVideo
import EditorCore
import XCTest
@testable import Editor

/// "Find highlights" on a real model (the demo project: red, green and blue clips of three seconds on V1, a 9 s
/// tone on A1). A steady tone has no highlight; the outputs are checked with highlights given by hand.
final class HighlightEngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("highlights-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func openDemo() async throws -> EditorModel {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        return model
    }

    func testRegionIsReadInGrey() throws {
        var made: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 10, 10, kCVPixelFormatType_32BGRA, nil, &made), kCVReturnSuccess)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<10 {
            for x in 0..<10 {
                let p = base + y * rowBytes + x * 4
                let white: UInt8 = x >= 5 && y < 5 ? 255 : 0   // the top right quarter is white
                p[0] = white; p[1] = white; p[2] = white; p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let grey = try XCTUnwrap(HighlightAnalysis.grey(buffer, region: HighlightRegion(x: 0.5, y: 0, width: 0.5, height: 0.5)))
        XCTAssertEqual(grey.width, 5)
        XCTAssertEqual(grey.luma.count, 25)
        XCTAssertTrue(grey.luma.allSatisfy { $0 >= 254 })
        let other = try XCTUnwrap(HighlightAnalysis.grey(buffer, region: HighlightRegion(x: 0, y: 0.5, width: 0.5, height: 0.5)))
        XCTAssertTrue(other.luma.allSatisfy { $0 == 0 })
    }

    func testASteadyToneHasNoHighlightAndIsReadOnce() async throws {
        let model = try await openDemo()
        let tone = await MainActor.run { model.project.audioTracks[0].clips[0] }
        let found = await model.findHighlights(inMedia: tone.mediaID)
        await MainActor.run {
            XCTAssertEqual(found?.count, 0)
            XCTAssertFalse(model.highlightProgress.isRunning)
            // Read once: picking again is instant, with any settings.
            XCTAssertNotNil(model.highlightScores(inMedia: tone.mediaID))
            XCTAssertGreaterThanOrEqual(model.highlightScores(inMedia: tone.mediaID)?.seconds.count ?? 0, 9)
            XCTAssertNotNil(model.highlights(inMedia: tone.mediaID, options: HighlightOptions(settings: HighlightSettings(threshold: 0.9))))
            model.close()
        }
        let streams = await model.soundStreamCount(of: tone.mediaID)
        XCTAssertEqual(streams, 1)
    }

    func testMetadataDiscoveryKeepsTheScanButReplacingTheFileInvalidatesIt() {
        let item = MediaItem(name: "Gameplay", kind: .video, fileName: "gameplay.mp4", duration: Time(seconds: 3))
        var discovered = item
        discovered.audioStreams = []
        discovered.frameRate = .fps30
        discovered.width = 640
        discovered.height = 360
        XCTAssertTrue(EditorModel.sameHighlightSource(item, discovered))
        var replaced = discovered
        replaced.fileName = "replacement.mp4"
        XCTAssertFalse(EditorModel.sameHighlightSource(item, replaced))
        replaced = discovered
        replaced.duration = Time(seconds: 4)
        XCTAssertFalse(EditorModel.sameHighlightSource(item, replaced))
        XCTAssertFalse(EditorModel.sameHighlightSource(item, nil))
    }

    func testThePictureIsReadWithARegion() async throws {
        let model = try await openDemo()
        let red = await MainActor.run { model.project.videoTracks[0].clips[0] }
        let found = await model.findHighlights(inClip: red.id, options: HighlightOptions(region: .topRightFeed))
        await MainActor.run {
            XCTAssertNotNil(found)
            XCTAssertNil(model.highlightScores(inMedia: red.mediaID)?.parts[.region])
            let scores = model.highlightScores(inMedia: red.mediaID, options: HighlightOptions(region: .topRightFeed))
            XCTAssertNotNil(scores?.parts[.motion])
            XCTAssertNotNil(scores?.parts[.region])
            model.close()
        }
    }

    func testMarkersSubclipsAndASequenceEachOneUndoStep() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            let tone = model.project.audioTracks[0].clips[0]
            let picks = [Highlight(range: TimeRange(start: Time(seconds: 1), end: Time(seconds: 3)), peak: Time(seconds: 2), score: 0.9),
                         Highlight(range: TimeRange(start: Time(seconds: 5), end: Time(seconds: 7)), peak: Time(seconds: 6), score: 0.8)]
            let markers = model.project.markers.count
            XCTAssertTrue(model.addHighlightMarkers(picks, mediaID: tone.mediaID))
            XCTAssertEqual(model.undoName, "Add highlight markers")
            XCTAssertEqual(model.project.markers.count, markers + 2)
            XCTAssertEqual(model.project.markers.first { $0.name == "Highlight 2" }?.time, Time(seconds: 5))
            model.undo()
            XCTAssertEqual(model.project.markers.count, markers)

            let made = model.makeHighlightSubclips(picks, mediaID: tone.mediaID)
            XCTAssertEqual(made?.subclips.count, 2)
            XCTAssertEqual(model.undoName, "Make highlight subclips")
            XCTAssertEqual(model.rootProject.panel.bin(made!.bin!)?.name, "Highlights")
            model.undo()

            let seq = model.assembleHighlights(picks, mediaID: tone.mediaID)
            XCTAssertNotNil(seq)
            XCTAssertEqual(model.undoName, "Assemble highlights")
            XCTAssertEqual(model.rootProject.nestedSequence(seq!)?.tracks.first?.clips.count, 2)
            XCTAssertEqual(model.rootProject.mediaItem(seq!)?.duration, Time(seconds: 4))
            model.undo()
            XCTAssertNil(model.rootProject.nestedSequence(seq!))
        }
    }

    @MainActor
    func testAssemblingOriginalWarnsWhenTheTimelineEditProtectsAPicture() async throws {
        let model = try await openDemo()
        defer { model.close() }
        let first = try XCTUnwrap(model.project.videoTracks.first?.clips.first)
        let position = try XCTUnwrap(model.project.locate(first.id))
        XCTAssertFalse(model.highlightSourceNeedsReview(first.mediaID))
        var mask = Mask(shape: .rectangle)
        mask.mode = .blur
        mask.centerX.keyframes = [Keyframe(time: .zero, value: 0.5)]
        XCTAssertTrue(model.edit("Protect picture") { p in
            p.tracks[position.track].clips[position.clip].masks = [mask]
        })
        XCTAssertTrue(model.highlightSourceNeedsReview(first.mediaID))
        model.undo()
        XCTAssertFalse(model.highlightSourceNeedsReview(first.mediaID))
    }

    @MainActor
    func testProtectedSourceRequiresAnExactOneUseDecisionIncludingRegistryAndNestedRepeats() async throws {
        let model = try await openDemo()
        defer { model.close() }
        let first = try XCTUnwrap(model.project.videoTracks.first?.clips.first)
        let picks = [Highlight(range: TimeRange(start: .zero, end: Time(seconds: 2)),
                               peak: Time(seconds: 1), score: 1)]
        let nested = try XCTUnwrap(model.assembleHighlights(picks, mediaID: first.mediaID))
        model.openSequence(nested)
        let repeatClip = try XCTUnwrap(model.project.videoTracks.first?.clips.first)
        let location = try XCTUnwrap(model.project.locate(repeatClip.id))
        var mask = Mask(shape: .rectangle)
        mask.mode = .blur
        mask.centerX.keyframes = [Keyframe(time: .zero, value: 0.5)]
        XCTAssertTrue(model.edit("Protect nested picture") { p in
            p.tracks[location.track].clips[location.clip].masks = [mask]
        })
        model.closeSequence()
        model.selection = first.id
        let before = model.rootProject
        XCTAssertNil(model.makeHighlightSubclips(picks, mediaID: first.mediaID))
        XCTAssertNil(model.assembleHighlights(picks, mediaID: first.mediaID))
        for id in ["media.highlightSubclips", "sequence.assembleHighlights"] {
            model.message = nil
            let action = try XCTUnwrap(EditorAction.named(id))
            let result = await action.performAndWait(model, argument: .id(first.mediaID))
            XCTAssertFalse(result)
            XCTAssertTrue(model.message?.contains("Find highlights") == true)
            XCTAssertFalse(model.highlightProgress.isRunning)
        }
        model.message = nil
        let context = try XCTUnwrap(model.highlightContext(first))
        let stale = try XCTUnwrap(model.reviewHighlightOriginal(picks, in: context, destination: .subclips))
        model.openSequence(nested)
        let staleResult = await model.confirmHighlightOriginal(stale)
        XCTAssertFalse(staleResult)
        model.closeSequence()
        model.selection = first.id
        let changed = try XCTUnwrap(model.reviewHighlightOriginal(picks, in: context, destination: .subclips))
        let changedResult = await model.confirmHighlightOriginal(changed) { false }
        XCTAssertFalse(changedResult)
        XCTAssertEqual(model.rootProject, before)
        let confirmed = try XCTUnwrap(model.reviewHighlightOriginal(picks, in: context, destination: .subclips))
        let made = await model.confirmHighlightOriginal(confirmed)
        XCTAssertTrue(made)
        XCTAssertEqual(model.undoName, "Make highlight subclips")
        model.undo()
        model.selection = first.id
        let replayed = await model.confirmHighlightOriginal(confirmed)
        XCTAssertFalse(replayed)
        XCTAssertNil(model.assembleHighlights(picks, mediaID: first.mediaID))
        XCTAssertEqual(model.rootProject, before)
    }

    func testActionsAreThere() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            for id in ["markers.addHighlightMarkers", "media.highlightSubclips", "sequence.assembleHighlights"] {
                XCTAssertNotNil(EditorAction.named(id), id)
            }
            model.selection = model.project.audioTracks[0].clips[0].id
            XCTAssertTrue(model.canPerform(actionID: "media.highlightSubclips"))
            XCTAssertTrue(model.canPerform(actionID: "markers.addHighlightMarkers"))
            model.selection = nil
            XCTAssertFalse(model.canPerform(actionID: "sequence.assembleHighlights"))
        }
    }

    func testDelayedMicrophoneStartsAtItsPresentationTimestamp() async throws {
        let file = root.appendingPathComponent("voice.m4a")
        try SampleMedia.makeTone(at: file, seconds: 2, frequency: 220)
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let original = try XCTUnwrap(tracks.first)
        let range = try await original.load(.timeRange)
        let composition = AVMutableComposition()
        let microphone = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio,
                                                                   preferredTrackID: kCMPersistentTrackID_Invalid))
        try microphone.insertTimeRange(range, of: original, at: CMTime(seconds: 2, preferredTimescale: 600))
        let voice = try XCTUnwrap(HighlightAnalysis.sound(composition, track: microphone, length: Time(seconds: 4),
                                                          tracksPitch: true, cancel: AnalysisCancelFlag(), progress: { _ in }))
        XCTAssertEqual(voice.loudness.count, 4)
        XCTAssertLessThan(try XCTUnwrap(voice.loudness.first), -80)
        XCTAssertGreaterThan(try XCTUnwrap(voice.loudness.last), -20)
    }

    @MainActor
    func testCacheRejectsOldSourceAndUnboundSignalsAfterReopen() async throws {
        let id = UUID()
        let found = HighlightSignals(mediaID: id, duration: Time(seconds: 9), voiceStream: 1)
        let cache = HighlightLibrary()
        try cache.save(found, in: root)
        let unbound = await cache.load(id, in: root, source: "first")
        XCTAssertNil(unbound)
        await cache.keep(found, in: root, source: "first")
        let reopened = HighlightLibrary()
        let other = await reopened.load(id, in: root, source: "replacement")
        XCTAssertNil(other)
        let valid = await reopened.load(id, in: root, source: "first")
        XCTAssertEqual(valid, found)
        XCTAssertNil(reopened.signals(for: id, in: root, source: "replacement"))
        let stored = try Data(contentsOf: root.appendingPathComponent(HighlightLibrary.fileName(id)))
        XCTAssertEqual(try JSONDecoder().decode(HighlightSignals.self, from: stored), found)
    }

    @MainActor
    func testCancelledScanCannotApplyMarkersOrLeaveProgressRunning() async throws {
        let model = try await openDemo()
        defer { model.close() }
        let clip = try XCTUnwrap(model.project.videoTracks.first?.clips.first)
        let markers = model.project.markers
        let task = Task { @MainActor in
            await model.markHighlights(inClip: clip.id, options: HighlightOptions(readPicture: true))
        }
        task.cancel()
        let applied = await task.value
        XCTAssertFalse(applied)
        XCTAssertEqual(model.project.markers, markers)
        XCTAssertFalse(model.highlightProgress.isRunning)
        XCTAssertTrue(model.highlightProgress.isCancelled)
    }
}
