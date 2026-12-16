import EditorCore
import XCTest
@testable import Editor

final class ProjectRecoveryTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let project = Project(name: "Saved version")
    private var folder: URL { root.appendingPathComponent(project.id.uuidString) }
    private var file: URL { folder.appendingPathComponent("project.json") }
    private var versions: URL { folder.appendingPathComponent(VersionIndex.folderName) }
    private let damaged = Data("{".utf8)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: versions, withIntermediateDirectories: true)
        let data = try ProjectFile.encode(project)
        let version = ProjectVersion(name: "Auto-save", kind: .automatic, created: Date(), project: project,
                                     byteCount: data.count, fingerprint: VersionIndex.fingerprint(data))
        try data.write(to: versions.appendingPathComponent(version.fileName))
        try VersionIndex(versions: [version]).encoded().write(to: versions.appendingPathComponent(VersionIndex.indexFileName))
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testStaleNoticeLeavesRepairedAndNewerProjectsUntouched() throws {
        try damaged.write(to: file)
        let notice = try XCTUnwrap(ProjectRecovery.scan(root).first)
        var repaired = project
        repaired.name = "New edits"
        let future = Data("{\"format\":\(Project.currentFormat + 1)}".utf8)
        for data in [try ProjectFile.encode(repaired), future] {
            try data.write(to: file, options: .atomic)
            XCTAssertThrowsError(try notice.recover(in: root))
            XCTAssertEqual(try Data(contentsOf: file), data)
            XCTAssertTrue(ProjectRecovery.scan(root).isEmpty)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("project.damaged-") })
    }

    func testReadFailureDoesNotMeanMissing() throws {
        let notice = try XCTUnwrap(ProjectRecovery.scan(root).first)
        XCTAssertEqual(notice.health, .missing)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertTrue(ProjectRecovery.scan(root).isEmpty)
        XCTAssertThrowsError(try notice.recover(in: root))
        XCTAssertTrue(try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }

    func testChangedVersionCannotReplaceTheOriginal() throws {
        try damaged.write(to: file)
        let notice = try XCTUnwrap(ProjectRecovery.scan(root).first)
        let version = try XCTUnwrap(notice.version)
        try ProjectFile.encode(Project(name: "Different")).write(to: versions.appendingPathComponent(version.fileName))
        XCTAssertThrowsError(try notice.recover(in: root))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        let refreshed = try XCTUnwrap(ProjectRecovery.scan(root).first)
        XCTAssertFalse(refreshed.canRecover)
    }

    func testNewerReadableVersionInvalidatesARecoveryNotice() throws {
        try damaged.write(to: file)
        let indexURL = versions.appendingPathComponent(VersionIndex.indexFileName)
        var index = try VersionIndex.decode(Data(contentsOf: indexURL))
        let older = try XCTUnwrap(index.newest)
        var edit = project
        edit.name = "Recovered edits"
        let data = try ProjectFile.encode(edit)
        let newer = ProjectVersion(name: "Auto-save", kind: .automatic, created: older.created.addingTimeInterval(60),
                                   project: edit, byteCount: data.count, fingerprint: VersionIndex.fingerprint(data))
        index.add(newer)
        try index.encoded().write(to: indexURL)
        let stale = try XCTUnwrap(ProjectRecovery.scan(root).first)
        XCTAssertEqual(stale.version, older)
        // The newest file becomes available after the scan. Both the older
        // file and the index are unchanged, but the recovery choice is stale.
        try data.write(to: versions.appendingPathComponent(newer.fileName))
        XCTAssertThrowsError(try stale.recover(in: root))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        let refreshed = try XCTUnwrap(ProjectRecovery.scan(root).first)
        XCTAssertEqual(refreshed.version, newer)
        try refreshed.recover(in: root)
        XCTAssertEqual(try ProjectFile.decode(Data(contentsOf: file)), edit)
    }

    func testRemovedVersionFileLeftOnDiskCannotBeRestoredFromAnOldNotice() throws {
        try damaged.write(to: file)
        let stale = try XCTUnwrap(ProjectRecovery.scan(root).first)
        let old = try XCTUnwrap(stale.version)
        let indexURL = versions.appendingPathComponent(VersionIndex.indexFileName)
        try VersionIndex().encoded().write(to: indexURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: versions.appendingPathComponent(old.fileName).path))
        XCTAssertThrowsError(try stale.recover(in: root))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func testScanSkipsChangedNewestVersionAndRestoresOlderCopy() throws {
        try damaged.write(to: file)
        let indexURL = versions.appendingPathComponent(VersionIndex.indexFileName)
        var index = try VersionIndex.decode(Data(contentsOf: indexURL))
        let older = try XCTUnwrap(index.newest)
        var newer = project
        newer.name = "New edit"
        let expected = try ProjectFile.encode(newer)
        let newest = ProjectVersion(name: "Auto-save", kind: .automatic, created: older.created.addingTimeInterval(60),
                                    project: newer, byteCount: expected.count, fingerprint: VersionIndex.fingerprint(expected))
        index.add(newest)
        try index.encoded().write(to: indexURL)
        // A valid project of the same size still has to match the saved fingerprint.
        newer.name = "Bad edit"
        let changed = try ProjectFile.encode(newer)
        XCTAssertEqual(changed.count, expected.count)
        try changed.write(to: versions.appendingPathComponent(newest.fileName))

        let notice = try XCTUnwrap(ProjectRecovery.scan(root).first)
        XCTAssertEqual(notice.version, older)
        try notice.recover(in: root)
        XCTAssertEqual(try ProjectFile.decode(Data(contentsOf: file)), project)
    }

    func testRestoresMissingAndDamagedFilesAndKeepsDamagedBytes() throws {
        let missing = try XCTUnwrap(ProjectRecovery.scan(root).first)
        try missing.recover(in: root)
        XCTAssertEqual(try ProjectFile.decode(Data(contentsOf: file)), project)
        try damaged.write(to: file)
        let notice = try XCTUnwrap(ProjectRecovery.scan(root).first)
        try notice.recover(in: root)
        XCTAssertEqual(try ProjectFile.decode(Data(contentsOf: file)), project)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let backup = try XCTUnwrap(names.first { $0.hasPrefix("project.damaged-") })
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(backup)), damaged)
    }
}
