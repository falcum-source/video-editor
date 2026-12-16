import EditorCore
import UIKit
import XCTest
@testable import Editor

final class MaskedProjectCoverTests: XCTestCase {
    @MainActor
    func testMissingRenderCannotShowRawOrPreviouslyCachedCover() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        var project = try store.create(name: "Private")
        let source = root.appendingPathComponent("Test.png")
        try SampleMedia.makeImage(at: source, width: 64, height: 64, color: SampleMedia.demoYellow)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: source)
        project.media.append(item)
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        try store.save(project)
        let editor = EditorModel(project: project, store: store)
        let home = EditorModel(project: try store.create(name: "Other"), store: store)
        defer {
            for model in [editor, home] {
                model.close()
                model.versionKeeper.flush()
                store.thumbnailer.cancel(model.rootProject.id)
            }
        }
        let size = CGSize(width: 120, height: 60)
        let url = store.thumbnailURL(project.id)
        // The source is readable. With no masks an unopened project gets a cover.
        await store.thumbnailer.make(editor)
        let previous = try Data(contentsOf: url)
        let original = await home.projectThumbnail(project.id, size: size)
        XCTAssertNotNil(original)

        XCTAssertTrue(editor.editProject("Blur") { edit in
            let mask = try edit.addMask(.ellipse, to: clip.id)
            try edit.updateMask(mask.id, in: clip.id) { $0.mode = .blur }
        })
        XCTAssertTrue(editor.saveNow())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        editor.undo()
        XCTAssertTrue(editor.saveNow())
        XCTAssertFalse(editor.rootProject.requiresMaskedCover)
        await store.thumbnailer.make(editor)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        editor.redo()
        XCTAssertTrue(editor.saveNow())
        XCTAssertTrue(editor.rootProject.requiresMaskedCover)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // Even if an older JPEG remains, a failed compositor render should
        // discard it and both Home code paths must avoid the raw PNG.
        try previous.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                              ofItemAtPath: url.path)
        store.thumbnailChanged(project.id)
        let stale = await home.projectThumbnail(project.id, size: size)
        XCTAssertNil(stale)
        await store.thumbnailer.make(editor)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(store.summary(project.id)?.thumbnailURL)
        let open = await editor.projectThumbnail(project.id, size: size)
        let closed = await home.projectThumbnail(project.id, size: size)
        XCTAssertNil(open)
        XCTAssertNil(closed)

        XCTAssertTrue(editor.editProject("Nest") { edit in
            try edit.nest(clipIDs: [clip.id])
            _ = try edit.insert(media: item.id, inTrack: edit.videoTracks[0].id, at: edit.duration)
        })
        XCTAssertTrue(editor.saveNow())
        XCTAssertTrue(editor.rootProject.requiresMaskedCover)
        await store.thumbnailer.make(editor)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let nested = await home.projectThumbnail(project.id, size: size)
        XCTAssertNil(nested)

        // A just-imported backup can have a *newer* JPEG than its JSON.
        try previous.write(to: url)
        store.reload()
        let restored = await home.projectThumbnail(project.id, size: size)
        XCTAssertNil(restored)
        let duplicate = try store.duplicate(project.id)
        let copy = await home.projectThumbnail(duplicate.id, size: size)
        XCTAssertNil(copy)
        try store.rename(duplicate.id, to: "Renamed")
        let renamed = await home.projectThumbnail(duplicate.id, size: size)
        XCTAssertNil(renamed)

        let archived = try await ProjectArchiver.export(editor.rootProject, from: store.folder(project.id),
                                                         to: root.appendingPathComponent("Delivery.destinova"),
                                                         options: ArchiveOptions(media: .none))
        let reader = try ZipReader(url: archived.url, codec: CompressionZipCodec())
        XCTAssertFalse(reader.entries.contains { $0.path == ProjectArchive.thumbnailPath })
    }
}
