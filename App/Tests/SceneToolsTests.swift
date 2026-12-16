import CoreVideo
import EditorCore
import XCTest
@testable import Editor

/// Scene edit detection, replace with clip and layouts on a real model (the demo project: red, green and blue
/// clips of three seconds on V1, a yellow picture over 2…5 s on V2).
final class SceneToolsTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("scenes-" + UUID().uuidString, isDirectory: true)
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

    func testHistogramCountsEachQuarterOfTheFrame() throws {
        var made: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 8, 4, kCVPixelFormatType_32BGRA, nil, &made), kCVReturnSuccess)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<4 {
            for x in 0..<8 {
                let p = base + y * rowBytes + x * 4
                // Blue on the left, red on the right.
                p[0] = x < 4 ? 255 : 0; p[1] = 0; p[2] = x < 4 ? 0 : 255; p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let h = SceneAnalysis.histogram(buffer)
        XCTAssertEqual(h.count, 256)
        XCTAssertEqual(h.reduce(0, +), 32)
        let blue = 3, red = 48
        XCTAssertEqual(h[blue], 8)               // top left
        XCTAssertEqual(h[64 + red], 8)           // top right
        XCTAssertEqual(h[128 + blue], 8)         // bottom left
        XCTAssertEqual(h[192 + red], 8)          // bottom right
    }

    func testOneShotHasNoSceneChange() async throws {
        let model = try await openDemo()
        let red = await MainActor.run { model.project.videoTracks[0].clips[0] }
        let found = await model.detectScenes(in: red.id)
        await MainActor.run {
            XCTAssertFalse(found)
            XCTAssertEqual(model.message, "No scene changes were found in the clip.")
            // Read once: the cuts for any sensitivity come at once now.
            XCTAssertEqual(model.sceneCuts(in: red.id), [])
            XCTAssertEqual(model.sceneCuts(in: red.id, settings: SceneDetectionSettings(sensitivity: 1)), [])
            XCTAssertFalse(model.analysis.isRunning)
        }
        let shots = await model.detectScenes(inMedia: red.mediaID)
        await MainActor.run {
            XCTAssertEqual(shots?.count, 1)
            XCTAssertNotNil(model.sceneShots(inMedia: red.mediaID))
            model.close()
        }
    }

    @MainActor
    func testCancelledCachedSceneCommandCannotSplitOrMark() async throws {
        let model = try await openDemo()
        defer { model.close() }
        let before = model.project
        let clip = before.videoTracks[0].clips[0]
        let media = try XCTUnwrap(before.mediaItem(clip.mediaID))
        let range = TimeRange(start: .zero, duration: media.duration)
        let signal = SceneSignal(mediaID: media.id, range: range, flashWindow: .zero,
                                 times: [.zero, Time(seconds: 1.5)], difference: [0, 1], flash: [1, 1])
        try SceneLibrary.shared.save(signal, in: model.analysisFolder)
        defer { SceneLibrary.shared.forget(media.id, in: model.analysisFolder) }
        XCTAssertEqual(model.sceneCuts(in: clip.id)?.count, 1)
        // The task cannot run on main until the await, by which time it is cancelled.
        let command = Task { @MainActor in
            await model.detectScenes(in: clip.id, markers: true, subclips: true)
        }
        command.cancel()
        let applied = await command.value
        XCTAssertFalse(applied)
        XCTAssertEqual(model.project, before)
        XCTAssertFalse(model.analysis.isRunning)
        XCTAssertTrue(model.analysis.begin(.scenes, clipID: clip.id))
        model.close()
        XCTAssertTrue(model.analysis.isCancelled)
        model.analysis.end()
    }

    func testShotsBecomeSubclipsInANewBin() async throws {
        let model = try await openDemo()
        await MainActor.run {
            let red = model.project.videoTracks[0].clips[0]
            let item = model.project.mediaItem(red.mediaID)!
            let half = Time(seconds: 1.5)
            let shots = [TimeRange(start: .zero, end: half), TimeRange(start: half, end: item.duration)]
            // One shot: nothing to make.
            XCTAssertNil(model.makeShotSubclips(of: red.mediaID, shots: [shots[0]]))
            XCTAssertEqual(model.message, "No scene changes were found in the video.")
            let made = model.makeShotSubclips(of: red.mediaID, shots: shots)
            let bin = made?.bin
            XCTAssertNotNil(bin)
            XCTAssertEqual(made?.subclips.count, 2)
            let panel = model.rootProject.panel
            XCTAssertEqual(bin.flatMap { panel.bin($0)?.name }, EditorModel.shotBinName(item.name))
            let subs = (made?.subclips ?? []).compactMap { panel.subclip($0) }
            XCTAssertEqual(subs.map(\.range), shots)
            XCTAssertEqual(subs.map(\.name), ["\(item.name) shot 1", "\(item.name) shot 2"])
            XCTAssertEqual(subs.map { model.rootProject.binOf($0.id) }, [bin, bin])
            // One undo step takes the bin and its subclips away.
            model.undo()
            XCTAssertTrue(model.rootProject.panel.subclips.isEmpty)
            XCTAssertNil(bin.flatMap { model.rootProject.panel.bin($0) })
            model.close()
        }
    }

    func testReplaceWithClipAndLayouts() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            let v1 = model.project.videoTracks[0].clips
            let red = v1[0], green = v1[1]
            model.selection = red.id
            XCTAssertTrue(model.canReplaceClip(red.id, with: green.mediaID))
            XCTAssertTrue(model.perform(actionID: "clip.replaceWithMedia", argument: .id(green.mediaID)))
            XCTAssertEqual(model.project.clip(red.id)?.mediaID, green.mediaID)
            XCTAssertEqual(model.project.clip(red.id)?.range, red.range)
            XCTAssertEqual(model.undoName, "Replace with clip")
            model.undo()
            XCTAssertEqual(model.project.clip(red.id)?.mediaID, red.mediaID)

            // At 2.5 s the yellow picture lies over the red clip: side by side.
            model.player.seek(to: Time(seconds: 2.5))
            let overlay = model.project.videoTracks[1].clips[0]
            XCTAssertEqual(model.layoutCandidates, [overlay.id, red.id])
            XCTAssertTrue(model.perform(actionID: "clip.layout.sideBySide"))
            XCTAssertEqual(model.undoName, "Split screen")
            XCTAssertLessThan(model.project.clip(overlay.id)!.transform.x, 0)
            XCTAssertGreaterThan(model.project.clip(red.id)!.transform.x, 0)
            XCTAssertEqual(model.project.problems(), [])
            model.undo()

            model.selection = overlay.id
            XCTAssertTrue(model.perform(actionID: "clip.pip.topRight"))
            XCTAssertEqual(model.undoName, "Picture in picture")
            XCTAssertGreaterThan(model.project.clip(overlay.id)!.transform.x, 0)
            XCTAssertTrue(model.perform(actionID: "clip.resetLayout"))
            XCTAssertEqual(model.project.clip(overlay.id)?.transform.x, 0)
            XCTAssertEqual(model.project.problems(), [])
        }
    }
}
