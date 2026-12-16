import EditorCore
import XCTest
@testable import Editor

final class RestoredAnalysisTests: XCTestCase {
    @MainActor
    func testRestoreDropsOnlyChangedRecordingsSignalsInTheDestination() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var current = try store.create(name: "Interviews")
        let library = MediaLibrary(folder: store.mediaFolder(current.id))
        for name in ["Changed", "Unchanged"] {
            let video = root.appendingPathComponent(name + ".mov")
            try await SampleMedia.makeVideo(at: video, width: 160, height: 90, seconds: 1, color: SampleMedia.demoRed)
            current.media.append(try await library.importFile(at: video))
        }
        try store.save(current)
        let model = EditorModel(project: current, store: store)
        defer {
            model.close()
            model.versionKeeper.flush()
            store.thumbnailer.cancel(current.id)
        }
        var earlier = current
        earlier.media[0].fileName = "original.mov"
        try await SampleMedia.makeVideo(at: library.url(earlier.media[0]), width: 160, height: 90,
                                        seconds: 1, color: SampleMedia.demoBlue)
        let version = try XCTUnwrap(model.versionKeeper.take(earlier, kind: .manual, name: "Earlier"))
        let live = model.analysisFolder
        for item in current.media {
            let range = TimeRange(start: .zero, duration: item.duration)
            let signal = SceneSignal(mediaID: item.id, range: range, flashWindow: .zero,
                                     times: [], difference: [], flash: [])
            try SceneLibrary.shared.save(signal, in: live)
            try HighlightLibrary.shared.save(.init(mediaID: item.id, duration: item.duration), in: live)
        }
        func check(_ folder: URL, changedStillPresent: Bool) {
            for (i, item) in current.media.enumerated() {
                let expected = i == 1 || changedStillPresent
                XCTAssertEqual(SceneLibrary.shared.signal(for: item.id, in: folder) != nil, expected)
                XCTAssertEqual(HighlightLibrary.shared.signals(for: item.id, in: folder) != nil, expected)
            }
        }
        let copy = try await model.restoreVersion(version, asCopy: true)
        check(store.folder(copy).appendingPathComponent(StabilizationLibrary.folderName, isDirectory: true),
              changedStillPresent: false)
        check(live, changedStillPresent: true)
        try await model.restoreVersion(version, asCopy: false)
        check(live, changedStillPresent: false)
    }
}
