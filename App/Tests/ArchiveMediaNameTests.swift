import EditorCore
import XCTest
@testable import Editor

final class ArchiveMediaNameTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var source: URL { root.appendingPathComponent("Source") }
    private var media: URL { source.appendingPathComponent(ProjectArchive.mediaFolder) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func recording(_ name: String) -> MediaItem {
        MediaItem(name: name, kind: .audio, fileName: name, duration: Time(seconds: 4), hasAudio: true)
    }

    private func reopen(_ archive: ArchiveExport) throws -> (Project, URL) {
        let result = try ProjectArchiver.unpack(archive.url, intoProjectsFolder: root)
        XCTAssertTrue(result.unlinked.isEmpty)
        let folder = root.appendingPathComponent(result.projectID.uuidString)
        let project = try ProjectFile.decode(Data(contentsOf: folder.appendingPathComponent(ProjectArchive.projectPath)))
        XCTAssertEqual(project.problems(), [])
        return (project, folder.appendingPathComponent(ProjectArchive.mediaFolder))
    }

    func testTrimmedNestedRecordingCannotTakeAnotherRecordingsName() async throws {
        var project = Project(name: "Interview", settings: ProjectSettings(frameRate: .fps30))
        let cut = recording("Cut.m4a")
        let full = recording(cut.id.uuidString + "-trim.m4a")
        let another = recording(cut.id.uuidString.lowercased() + "-Trim-2.m4a")
        project.media = [cut, full, another]
        for (index, item) in project.media.enumerated() {
            try SampleMedia.makeTone(at: media.appendingPathComponent(item.fileName), seconds: 4,
                                     frequency: Double(index + 1) * 220)
        }
        let track = try XCTUnwrap(project.audioTracks.first).id
        let one = try project.insert(media: cut.id, inTrack: track, at: .zero)
        let two = try project.insert(media: full.id, inTrack: track, at: Time(seconds: 4))
        _ = try project.insert(media: another.id, inTrack: track, at: Time(seconds: 8))
        try project.trimStart(one.id, to: Time(seconds: 1))
        try project.nest(clipIDs: [one.id, two.id], name: "Dialog")

        let archive = try await ProjectArchiver.export(project, from: source, to: root.appendingPathComponent("Cut.destinova"),
                                                       options: ArchiveOptions(media: .trimmed, handle: .zero))
        let manifest = try ProjectArchiver.readManifest(archive.url)
        XCTAssertTrue(manifest.media.allSatisfy(\.isIncluded))
        XCTAssertEqual(Set(manifest.media.map { $0.fileName.uppercased() }).count, 3)
        let (back, files) = try reopen(archive)
        let inside = try XCTUnwrap(back.nested.first)
        XCTAssertEqual(Set(inside.tracks.flatMap(\.clips).map(\.mediaID)), [cut.id, full.id])
        XCTAssertLessThan(try XCTUnwrap(back.mediaItem(cut.id)).duration, cut.duration)
        for item in [full, another] {
            XCTAssertEqual(back.mediaItem(item.id)?.fileName, item.fileName)
            XCTAssertEqual(try Data(contentsOf: files.appendingPathComponent(item.fileName)),
                           try Data(contentsOf: media.appendingPathComponent(item.fileName)))
        }
    }

    func testOfflineOriginalIsNotRelinkedToTheNewTrim() async throws {
        var project = Project(name: "Offline", settings: ProjectSettings(frameRate: .fps30))
        let cut = recording("Cut.m4a")
        let offline = recording(cut.id.uuidString + "-trim.m4a")
        project.media = [cut, offline]
        try SampleMedia.makeTone(at: media.appendingPathComponent(cut.fileName), seconds: 4)
        let track = try XCTUnwrap(project.audioTracks.first).id
        let first = try project.insert(media: cut.id, inTrack: track, at: .zero)
        _ = try project.insert(media: offline.id, inTrack: track, at: Time(seconds: 4))
        try project.trimStart(first.id, to: Time(seconds: 1))
        let archive = try await ProjectArchiver.export(project, from: source, to: root.appendingPathComponent("Offline.destinova"),
                                                       options: ArchiveOptions(media: .trimmed, handle: .zero))
        let result = try ProjectArchiver.unpack(archive.url, intoProjectsFolder: root)
        XCTAssertEqual(result.unlinked.map(\.id), [offline.id])
        let file = root.appendingPathComponent(result.projectID.uuidString).appendingPathComponent(ProjectArchive.projectPath)
        let restored = try ProjectFile.decode(Data(contentsOf: file))
        XCTAssertEqual(restored.mediaItem(offline.id)?.fileName, "")
        XCTAssertLessThan(try XCTUnwrap(restored.mediaItem(cut.id)).duration, cut.duration)
    }

    func testSharedRecordingListsBothMediaIDsButStoresTheBytesOnce() async throws {
        var project = Project(name: "Aliases")
        let a = recording("Reuse.m4a"), b = recording(a.fileName)
        project.media = [a, b]
        let bytes = Data([1, 2, 3])
        try bytes.write(to: media.appendingPathComponent(a.fileName))
        let track = try XCTUnwrap(project.audioTracks.first).id
        let first = try project.insert(media: a.id, inTrack: track, at: .zero)
        _ = try project.insert(media: b.id, inTrack: track, at: Time(seconds: 4))
        try project.nest(clipIDs: [first.id], name: "Intro")

        let archive = try await ProjectArchiver.export(project, from: source, to: root.appendingPathComponent("All.destinova"),
                                                       options: ArchiveOptions(media: .all))
        let manifest = try ProjectArchiver.readManifest(archive.url)
        XCTAssertEqual(manifest.media.map(\.mediaID), [a.id, b.id])
        XCTAssertEqual(manifest.media.map(\.fileName), [a.fileName, b.fileName])
        XCTAssertEqual(manifest.totalMediaBytes, Int64(bytes.count))
        let (back, files) = try reopen(archive)
        XCTAssertTrue(back.mediaUsedAnywhere.isSuperset(of: [a.id, b.id]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.path), [a.fileName])
        XCTAssertEqual(try Data(contentsOf: files.appendingPathComponent(a.fileName)), bytes)
    }
}
