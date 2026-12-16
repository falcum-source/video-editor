import EditorCore
import XCTest
@testable import Editor

final class OfflineArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testExistingOfflineTakeIsReportedAndCannotAdoptAnotherTakesFile() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Two recorders")
        let offline = MediaItem(name: "Interview.m4a", kind: .audio, fileName: "", duration: Time(seconds: 4), hasAudio: true)
        var online = offline
        online.id = UUID()
        online.fileName = "imported.m4a"
        project.media = [offline, online]
        let track = try XCTUnwrap(project.audioTracks.first).id
        _ = try project.insert(media: offline.id, inTrack: track, at: .zero)
        _ = try project.insert(media: online.id, inTrack: track, at: Time(seconds: 4))
        let bytes = Data([1, 2, 3])
        try bytes.write(to: store.mediaFolder(project.id).appendingPathComponent(online.fileName))
        try store.save(project)

        for mode in [ArchiveMediaMode.all, .none] {
            let archive = try await ProjectArchiver.export(project, from: store.folder(project.id),
                                                           to: root.appendingPathComponent("Cut.destinova"),
                                                           options: ArchiveOptions(media: mode))
            let receipt = try ProjectArchiver.unpack(archive.url, intoProjectsFolder: store.root)
            let reopened = try ProjectStore(root: store.root).open(receipt.projectID)
            XCTAssertEqual(reopened.media.map(\.id), [offline.id, online.id])
            XCTAssertEqual(Set(receipt.unlinked.map(\.id)), Set(reopened.unlinkedMedia.map(\.id)))
            XCTAssertEqual(receipt.notes.count, 1)
            if mode == .none {
                XCTAssertEqual(receipt.unlinked.count, 2)
                XCTAssertTrue(archive.notes.isEmpty)
                continue
            }
            XCTAssertEqual(receipt.unlinked.map(\.id), [offline.id])
            XCTAssertEqual(archive.notes.count, 1)
            XCTAssertEqual(archive.notes.first?.contains(offline.name), true)
            let linked = store.mediaFolder(receipt.projectID).appendingPathComponent(online.fileName)
            XCTAssertEqual(try Data(contentsOf: linked), bytes)

            let card = root.appendingPathComponent("Card")
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
            try bytes.write(to: card.appendingPathComponent(offline.name))
            let index = try RelinkFolderIndex(card)
            let matches = index.matches(missing: reopened.unlinkedMedia, names: [:], allMedia: reopened.media)
            XCTAssertEqual(matches[offline.id], .ambiguous)
        }
        XCTAssertEqual(try store.open(project.id), project)
    }

    func testStoredAliasesRemainExactButOriginalNamesAndStemsNeedReview() throws {
        let recording = root.appendingPathComponent("Camera.mov")
        try Data([1]).write(to: recording)
        let index = try RelinkFolderIndex(root)
        let a = MediaItem(name: "Wide", kind: .video, fileName: "Camera.mov", duration: Time(seconds: 1))
        var b = a
        b.id = UUID()
        b.name = "Close"
        let exact = index.matches(missing: [a, b], names: [:])
        XCTAssertEqual(exact[a.id], .unique(recording))
        XCTAssertEqual(exact[b.id], .unique(recording))
        b.fileName = "CAMERA.mov"
        XCTAssertEqual(index.matches(missing: [a, b], names: [:])[b.id], .ambiguous)
        b.fileName = "local-copy.mov"
        let original = [b.id: "CAMERA.mov"]
        XCTAssertEqual(index.matches(missing: [a], names: original, allMedia: [a, b])[a.id], .unique(recording))
        var missing = a
        missing.fileName = ""
        for name in ["Camera.mov", "camera", "Camera.mxf"] {
            let names = [missing.id: name, b.id: "CAMERA.mov"]
            XCTAssertEqual(index.matches(missing: [missing], names: names, allMedia: [missing, b])[missing.id], .ambiguous)
            XCTAssertEqual(index.matches(missing: [missing], names: names, allMedia: [missing])[missing.id], .unique(recording))
        }
    }
}
