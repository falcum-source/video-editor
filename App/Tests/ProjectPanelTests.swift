import EditorCore
import XCTest
@testable import Editor

/// The Project panel on a real model: file details read from real files, bins and subclips as undo steps.
final class ProjectPanelTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("panel-" + UUID().uuidString, isDirectory: true)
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

    func testDetailsAreReadWithoutAnUndoStep() async throws {
        let model = try await openDemo()
        await model.fillMediaDetails()
        try await MainActor.run {
            let red = try XCTUnwrap(model.rootProject.media.first { $0.name == "Red" })
            let details = try XCTUnwrap(model.panel.entry(red.id)?.details)
            XCTAssertNotNil(details.added)
            XCTAssertNotNil(details.videoCodec)
            let tone = try XCTUnwrap(model.rootProject.media.first { $0.name == "Tone" })
            XCTAssertEqual(model.panel.entry(tone.id)?.details?.audioCodec, "AAC")
            let yellow = try XCTUnwrap(model.rootProject.media.first { $0.name == "Yellow" })
            XCTAssertEqual(model.panel.entry(yellow.id)?.details?.videoCodec, "PNG")
            XCTAssertFalse(model.canUndo)
        }
    }

    func testBatchRatingsAndSmartBinUpdateUndoIndependently() async throws {
        let model = try await openDemo()
        try await MainActor.run {
            defer { model.close() }
            let ids = model.rootProject.media.prefix(2).map(\.id)
            XCTAssertEqual(ids.count, 2)
            let saved = try XCTUnwrap(model.addSmartBin(name: "Picks", filter: MediaFilter()))
            let count = model.smartBinItems(saved).count
            XCTAssertTrue(model.setRating(4, of: ids))
            var picks = MediaFilter()
            picks.minRating = 4
            XCTAssertTrue(model.updateSmartBin(saved, filter: picks))
            XCTAssertEqual(Set(model.smartBinItems(saved).map(\.id)), Set(ids))
            model.undo()
            XCTAssertEqual(model.smartBinItems(saved).count, count)
            XCTAssertEqual(model.searchMedia(picks).count, 2)
            model.undo()
            XCTAssertTrue(model.searchMedia(picks).isEmpty)
        }
    }

    func testBinsAndSubclipsAreUndoSteps() async throws {
        let model = try await openDemo()
        try await MainActor.run {
            let red = try XCTUnwrap(model.rootProject.media.first { $0.name == "Red" })
            let bin = try XCTUnwrap(model.addBin(name: "Colours"))
            XCTAssertTrue(model.moveToBin([red.id], bin))
            XCTAssertEqual(model.binContents(bin).items.map(\.id), [red.id])
            let sub = try XCTUnwrap(model.makeSubclip(of: red.id, range: TimeRange(start: .zero, end: Time(seconds: 1))))
            XCTAssertEqual(model.binContents(bin).items.count, 2)
            let before = model.usageCount(red.id)
            XCTAssertTrue(model.placeItem(sub, at: Time(seconds: 20)))
            XCTAssertEqual(model.selectedClip?.duration, Time(seconds: 1))
            XCTAssertEqual(model.usageCount(red.id), before + 1)
            XCTAssertEqual(model.usageCount(sub), before + 1)
            let use = try XCTUnwrap(model.whereUsed(sub).last)
            XCTAssertTrue(model.reveal(use))
            XCTAssertEqual(model.timelineName(of: use), "Main")
            model.undo(); model.undo(); model.undo(); model.undo()
            XCTAssertTrue(model.panel.bins.isEmpty)
            XCTAssertTrue(model.panel.subclips.isEmpty)
            // Media a timeline uses can't be deleted from the panel.
            XCTAssertFalse(model.removeFromProject([red.id]))
            XCTAssertNotNil(model.message)
        }
    }
}
