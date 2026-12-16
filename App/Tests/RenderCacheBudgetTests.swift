import EditorCore
import Foundation
import XCTest
@testable import Editor

final class RenderCacheBudgetTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let one = String(repeating: "1", count: 64)
    private let two = String(repeating: "2", count: 64)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func store() throws -> RenderCacheStore {
        let result = RenderCacheStore(projectID: UUID(), root: root)
        try FileManager.default.createDirectory(at: result.folder, withIntermediateDirectories: true)
        return result
    }

    private func scan(_ cache: RenderCacheStore, limit: Int64?, keep: Set<String> = [],
                      others: Set<String> = []) -> RenderCacheBudget {
        RenderCacheBudget(folder: cache.folder, files: RenderCacheStore.files(in: root), limit: limit,
                          keep: keep, otherFolders: others)
    }

    func testScanCoalescesRenderBurstsAndDeleteSupersedesEviction() {
        var scan = RenderCacheScan()
        XCTAssertTrue(scan.begin(prune: false))
        for _ in 0..<1800 { XCTAssertFalse(scan.begin(prune: true)) }
        XCTAssertEqual(scan.finish(), true)
        XCTAssertTrue(scan.begin(prune: true))
        XCTAssertFalse(scan.begin(prune: false))
        XCTAssertEqual(scan.finish(), false)
        XCTAssertTrue(scan.begin(prune: false))
        XCTAssertNil(scan.finish())
        XCTAssertTrue(scan.begin(prune: true))
        scan.cancelPruning()
        XCTAssertEqual(scan.finish(), false)
        XCTAssertTrue(scan.begin(prune: true))
        XCTAssertNil(scan.finish())
    }

    func testLimitsProtectedHashesAndPartialFilesAcrossProjects() throws {
        let a = try store(), b = try store()
        try Data(count: 300).write(to: a.url(for: one))
        try Data(count: 400).write(to: a.url(for: two))
        try Data(count: 500).write(to: b.url(for: one))
        try Data(count: 800).write(to: b.partialURL(for: two))
        let under = scan(a, limit: 1200)
        XCTAssertEqual(under.mine, 700)
        XCTAssertEqual(under.total, 1200)
        XCTAssertTrue(under.candidates.isEmpty)
        XCTAssertTrue(scan(a, limit: nil).candidates.isEmpty)
        let kept = scan(a, limit: 0, keep: [one, two], others: [b.folder.standardizedFileURL.path])
        XCTAssertTrue(kept.candidates.isEmpty, "No retry loop for an entirely protected cache")
        var budget = scan(a, limit: 700, keep: [one, two])
        XCTAssertEqual(budget.candidates.count, 1)
        XCTAssertNil(budget.removeNext(keep: [one, two], otherFolders: []))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.url(for: one).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.partialURL(for: two).path))
        XCTAssertEqual(budget.total, 700)
        XCTAssertEqual(budget.mine, 700)
        budget = scan(a, limit: 300, keep: [one])
        XCTAssertEqual(budget.removeNext(keep: [one], otherFolders: []), two)
        XCTAssertEqual(budget.mine, 300)
        XCTAssertEqual(budget.total, 300)
        XCTAssertEqual(a.hashesOnDisk(), [one])
    }

    func testUndoReplacementAndAnotherWindowProtectFilesAfterScan() throws {
        let a = try store(), b = try store()
        let editor = RenderCacheLease(a.folder)
        try Data(count: 100).write(to: a.url(for: one))
        try Data(count: 100).write(to: a.url(for: two))
        try Data(count: 100).write(to: b.url(for: one))
        var budget = scan(a, limit: 0)
        XCTAssertEqual(budget.candidates.count, 3)
        let other = RenderCacheLease(b.folder)
        try Data(repeating: 1, count: 100).write(to: a.url(for: two), options: .atomic)
        withExtendedLifetime(other) {
            while !budget.candidates.isEmpty {
                XCTAssertNil(budget.removeNext(keep: [one], otherFolders: editor.otherFolders))
            }
        }
        XCTAssertEqual(a.hashesOnDisk(), [one, two])
        XCTAssertEqual(b.hashesOnDisk(), [one])
        let sameProject = RenderCacheLease(a.folder)
        let active = a.partialURL(for: "unfinished")
        try Data(count: 40).write(to: active)
        withExtendedLifetime(sameProject) {
            let shared = editor.otherFolders.contains(a.folder.standardizedFileURL.path)
            XCTAssertTrue(shared)
            XCTAssertEqual(a.hashesOnDisk(removingPartials: !shared), [one, two])
            XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
        }
    }
}
