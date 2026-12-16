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
}
