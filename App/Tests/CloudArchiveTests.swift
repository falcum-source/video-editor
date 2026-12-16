import EditorCore
import XCTest
@testable import Editor

/// Exercise the coordinated save in a local directory so the tests never touch a person's iCloud Drive.
final class CloudArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var source: URL { root.appendingPathComponent("Source", isDirectory: true) }
    private var folder: URL { root.appendingPathComponent("Documents", isDirectory: true) }
    private var target: URL { folder.appendingPathComponent("Trip.destinova") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testSaveReturnsPublishedArchiveWithMissingMediaNotes() async throws {
        var project = Project(name: "Trip")
        project.media.append(MediaItem(name: "Sunrise", kind: .video, fileName: "missing.mov", duration: Time(seconds: 2)))
        let result = try await CloudArchives.save(project, from: source, in: folder, options: ArchiveOptions())
        XCTAssertEqual(result.url.resolvingSymlinksInPath(), target.resolvingSymlinksInPath())
        XCTAssertEqual(try ProjectArchiver.readManifest(result.url).projectID, project.id)
        XCTAssertEqual(result.manifest.media.first?.isIncluded, false)
        XCTAssertTrue(result.notes.contains { $0.contains("Sunrise") })
    }

    func testCloudReplacementCannotBeSavedOrSharedAsTheEarlierArchive() async throws {
        let project = Project(name: "Trip")
        let archive = try await CloudArchives.save(project, from: source, in: folder, options: ArchiveOptions())
        let file = PublishedFile(url: archive.url, token: try XCTUnwrap(archive.publishedToken))
        let prepared = try await VerifiedShare.prepare([file])
        try Data("changed".utf8).write(to: archive.url, options: .atomic)
        try withExtendedLifetime(prepared) {
            XCTAssertEqual(try ProjectArchiver.readManifest(XCTUnwrap(prepared.urls.first)).projectID, project.id)
        }
        do {
            _ = try await VerifiedShare.prepare([file])
            XCTFail("A changed public path could be shared")
        } catch VerifiedShare.Failure.changed {}
    }

    func testDuplicatePreservesExistingBytes() async throws {
        try await assertDuplicate(at: target)
    }

    func testCopyPreservesShareSourceAndDoesNotReplacePreviousCopy() async throws {
        let sharing = source.appendingPathComponent(target.lastPathComponent)
        let first = Data("first".utf8)
        let second = Data("second".utf8)
        try first.write(to: sharing)
        let published = try await CloudArchives.save(sharing, in: folder)
        XCTAssertEqual(try Data(contentsOf: sharing), first)
        try second.write(to: sharing)
        do {
            _ = try await CloudArchives.save(sharing, in: folder)
            XCTFail("An existing archive must not be replaced")
        } catch CloudArchives.Failure.alreadyExists {}
        XCTAssertEqual(try Data(contentsOf: published), first)
        XCTAssertEqual(try Data(contentsOf: sharing), second)
    }

    func testPreparedArchiveCannotPublishASymlinkToAnUnrelatedFile() async throws {
        let other = source.appendingPathComponent("Original.mov")
        let bytes = Data([1, 2])
        try bytes.write(to: other)
        let link = source.appendingPathComponent(target.lastPathComponent)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        do {
            _ = try await CloudArchives.save(link, in: folder)
            XCTFail("Copied a file outside the prepared archive")
        } catch ArchiveFailure.archiveChanged {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try Data(contentsOf: other), bytes)
    }

    func testUndownloadedArchiveAlsoReservesItsName() async throws {
        try await assertDuplicate(at: folder.appendingPathComponent(".Trip.destinova.icloud"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    private func assertDuplicate(at existing: URL) async throws {
        let original = Data("original".utf8)
        try original.write(to: existing)
        do {
            _ = try await CloudArchives.save(Project(name: "Trip"), from: source, in: folder, options: ArchiveOptions())
            XCTFail("An existing name should be refused")
        } catch CloudArchives.Failure.alreadyExists {}
        XCTAssertEqual(try Data(contentsOf: existing), original)
    }

    func testConcurrentSavesPublishOnlyTheWinningProject() async throws {
        let winners = try await withThrowingTaskGroup(of: UUID?.self) { group in
            for name in ["Trip", "Trip."] { // Both names become Trip.destinova.
                group.addTask { [source, folder] in
                    let project = Project(name: name)
                    do {
                        _ = try await CloudArchives.save(project, from: source, in: folder, options: ArchiveOptions())
                        return project.id
                    } catch CloudArchives.Failure.alreadyExists { return nil }
                }
            }
            var saved: [UUID] = []
            for try await id in group {
                if let id { saved.append(id) }
            }
            return saved
        }
        XCTAssertEqual(winners, [try ProjectArchiver.readManifest(target).projectID])
    }
}
