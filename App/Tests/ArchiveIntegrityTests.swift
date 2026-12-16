import EditorCore
import XCTest
@testable import Editor

final class ArchiveIntegrityTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var target: URL { root.appendingPathComponent("Cut.destinova") }
    private var source: URL { root.appendingPathComponent("Cut") }
    private var media: URL { source.appendingPathComponent(ProjectArchive.mediaFolder) }
    private var projects: URL { root.appendingPathComponent("Projects") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func fixture() throws -> Project {
        var project = Project(name: "Cut")
        let item = MediaItem(name: "Camera", kind: .video, fileName: "clip.mov", duration: Time(seconds: 1))
        project.media = [item]
        try Data(repeating: 5, count: 2 << 20).write(to: media.appendingPathComponent(item.fileName))
        return project
    }

    func testPreparingSecondShareLeavesFirstIntact() throws {
        let first = try ProjectArchiver.temporaryURL(for: "Same")
        defer { try? FileManager.default.removeItem(at: first.deletingLastPathComponent()) }
        let data = Data("first".utf8)
        try data.write(to: first)
        let second = try ProjectArchiver.temporaryURL(for: "Same")
        defer { try? FileManager.default.removeItem(at: second.deletingLastPathComponent()) }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.lastPathComponent, second.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: first), data)
    }

    func testCancellationDuringLastMediaPreservesPreviousExport() async throws {
        let project = try fixture()
        let file = media.appendingPathComponent(project.media[0].fileName)
        let original = Data("previous".utf8)
        try original.write(to: target)
        let task = Task {
            try await ProjectArchiver.export(project, from: source, to: target, options: ArchiveOptions()) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                // If packing reads another chunk it will fail with sourceChanged,
                // rather than stopping at the requested cancellation boundary.
                do {
                    let writer = try FileHandle(forWritingTo: file)
                    defer { try? writer.close() }
                    try writer.truncate(atOffset: 1 << 20)
                } catch { XCTFail(error.localizedDescription) }
            }
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled archive was published")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".partial") })
    }

    func testCancellationDuringLastExtractCleansUpStagingFolder() async throws {
        let made = try await ProjectArchiver.export(fixture(), from: source, to: target, options: ArchiveOptions())
        let projects = self.projects
        let task = Task {
            try ProjectArchiver.unpack(made.url, intoProjectsFolder: projects) { _ in
                // Force-quit can bypass cleanup at this point. No temporary
                // media may live under the durable Projects folder.
                XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: projects.path), [])
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled import was listed")
        } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: projects.path), [])
    }

    func testFailedPublicationCannotRemoveExistingDirectory() async throws {
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let document = target.appendingPathComponent("existing.txt")
        let contents = Data("existing".utf8)
        try contents.write(to: document)
        do {
            _ = try await ProjectArchiver.export(fixture(), from: source, to: target, options: ArchiveOptions())
            XCTFail("Destination folder was replaced")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: document), contents)
    }

    func testChangedMediaCannotPublishMixedFramesEvenWhenFileSizeMatches() async throws {
        let project = try fixture()
        let file = media.appendingPathComponent(project.media[0].fileName)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                              ofItemAtPath: file.path)
        do {
            _ = try await ProjectArchiver.export(project, from: source, to: target, options: ArchiveOptions()) { value in
                guard value > 0 && value < 1 else { return }
                do {
                    let writer = try FileHandle(forWritingTo: file)
                    defer { try? writer.close() }
                    try writer.seek(toOffset: 1 << 20)
                    try writer.write(contentsOf: Data([12]))
                } catch { XCTFail(error.localizedDescription) }
            }
            XCTFail("A ZIP checksum cannot identify a mixture of two recordings")
        } catch ArchiveFailure.recordingChanged {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testStoredSizeMismatchRejectsImportAndLeavesNoProject() async throws {
        let made = try await ProjectArchiver.export(fixture(), from: source, to: target, options: ArchiveOptions())
        var bytes = try Data(contentsOf: made.url)
        // A damaged central directory can understate the bytes that will be extracted.
        let last = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4b, 0x01, 0x02]), options: .backwards))
        let size = last.lowerBound + 24
        bytes.replaceSubrange(size..<(size + 4), with: [1, 0, 0, 0])
        try bytes.write(to: target)
        XCTAssertThrowsError(try ProjectArchiver.unpack(target, intoProjectsFolder: projects)) {
            XCTAssertEqual($0 as? ArchiveFailure, .damaged)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: projects.path), [])
    }

    func testRepeatedImportOfSameIDNeverConsumesExistingStagingData() async throws {
        let made = try await ProjectArchiver.export(fixture(), from: source, to: target, options: ArchiveOptions())
        let id = UUID()
        let existing = projects.appendingPathComponent(".import-" + id.uuidString)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let marker = existing.appendingPathComponent("owned")
        try Data("keep".utf8).write(to: marker)
        let imported = try ProjectArchiver.unpack(made.url, intoProjectsFolder: projects, newID: id)
        XCTAssertEqual(imported.projectID, id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: projects.appendingPathComponent(id.uuidString + "/owned").path))
        XCTAssertThrowsError(try ProjectArchiver.unpack(made.url, intoProjectsFolder: projects, newID: id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testDestinationClaimedMidImportIsNotReplacedEvenWhenEmpty() async throws {
        let made = try await ProjectArchiver.export(fixture(), from: source, to: target, options: ArchiveOptions())
        let id = UUID()
        let destination = projects.appendingPathComponent(id.uuidString, isDirectory: true)
        XCTAssertThrowsError(try ProjectArchiver.unpack(made.url, intoProjectsFolder: projects, newID: id) { _ in
            try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        }) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteFileExists)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: projects.path), [id.uuidString])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testQueuedArchiveReplacedBeforeOrDuringExtractionIsNotPublished() async throws {
        let made = try await ProjectArchiver.export(fixture(), from: source, to: target, options: ArchiveOptions())
        let original = try XCTUnwrap(MediaFileIdentity.readOnWorker(made.url))
        let bytes = try Data(contentsOf: made.url)
        try bytes.write(to: made.url, options: .atomic)
        XCTAssertThrowsError(try ProjectArchiver.unpack(made.url, intoProjectsFolder: projects, expected: original)) {
            XCTAssertEqual($0 as? ArchiveFailure, .archiveChanged)
        }
        let selected = try XCTUnwrap(MediaFileIdentity.readOnWorker(made.url))
        do {
            _ = try ProjectArchiver.unpack(made.url, intoProjectsFolder: projects, expected: selected) { fraction in
                if fraction > 0, fraction < 1, MediaFileIdentity.readOnWorker(made.url) == selected {
                    do { try bytes.write(to: made.url, options: .atomic) }
                    catch { XCTFail(error.localizedDescription) }
                }
            }
            XCTFail("Selection changed before publication")
        } catch ArchiveFailure.archiveChanged {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: projects.path), [])
        let explicitRetry = try ProjectArchiver.unpack(made.url, intoProjectsFolder: projects,
                                                       expected: MediaFileIdentity.readOnWorker(made.url))
        XCTAssertEqual(explicitRetry.name, "Cut")
    }
}
