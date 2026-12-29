import XCTest
@testable import Editor

final class GalleryImportProgressTests: XCTestCase {
    func testLateDownloadsCannotChangeNextItemOrNextBatch() {
        let progress = GalleryImportProgress()
        progress.begin(2)
        let old = progress.generation
        progress.item(0)
        progress.within(0, 0.5, generation: old)
        progress.within(0, 0.2, generation: old)
        XCTAssertEqual(progress.fraction, 0.25)
        progress.item(1)
        progress.within(0, 0.9, generation: old)
        XCTAssertEqual(progress.fraction, 0.5)
        progress.end()
        progress.begin(1)
        progress.item(0)
        progress.within(0, 1, generation: old)
        progress.within(0, .nan, generation: progress.generation)
        XCTAssertEqual(progress.fraction, 0)
    }

    func testCancellationOnlyAppliesDuringStaging() {
        let progress = GalleryImportProgress()
        progress.begin(1)
        let first = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        progress.attach(first)
        let previous = progress.generation
        progress.checkingItem(0, count: 1)
        XCTAssertTrue(progress.canCancel)
        progress.cancel(generation: previous)
        XCTAssertTrue(first.isCancelled)
        XCTAssertFalse(progress.canCancel)
        XCTAssertEqual(progress.finalStep, .cancelling)
        progress.finishCopying()
        XCTAssertEqual(progress.finalStep, .cancelling)
        progress.end()
        XCTAssertNil(progress.finalStep)

        progress.begin(1)
        let committing = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        defer { committing.cancel() }
        progress.attach(committing)
        progress.item(0)
        progress.within(0, 0.6)
        let current = progress.generation
        progress.cancel(generation: previous)
        XCTAssertTrue(progress.canCancel)
        XCTAssertNil(progress.finalStep)
        XCTAssertEqual(progress.displayedFraction, 0.6)
        progress.finishCopying()
        progress.cancel(generation: current)
        progress.cancel()
        XCTAssertEqual(progress.finalStep, .finishing)
        XCTAssertNil(progress.displayedFraction)
        XCTAssertFalse(committing.isCancelled)
        XCTAssertFalse(progress.canCancel)
        progress.end()
        XCTAssertFalse(progress.isRunning)
    }

    func testFilesWaitShowsActivityAndLateReportsCannotFinishTheNextImport() {
        let progress = GalleryImportProgress()
        progress.begin(2, files: true)
        let token = progress.generation
        progress.item(0)
        XCTAssertNil(progress.displayedFraction)
        progress.within(0, 0.5, generation: token)
        XCTAssertEqual(progress.displayedFraction, 0.25)
        progress.item(1)
        XCTAssertNil(progress.displayedFraction)
        progress.cancel()
        progress.within(1, 1, generation: token)
        XCTAssertEqual(progress.fraction, 0.5)
        progress.end()
        progress.begin(1)
        progress.item(0)
        progress.within(0, 1, generation: token)
        XCTAssertFalse(progress.isFiles)
        XCTAssertEqual(progress.displayedFraction, 0)
    }

    func testMissingGalleryAccessNeverFetchesOrPrompts() async throws {
        for status in [GalleryAccess.notAsked, .denied, .restricted] {
            do {
                _ = try await GalleryFetch.authorizedFile(for: "item", access: { status }, lookup: { id in
                    XCTFail("Tried to fetch without access")
                    return id
                }, download: { _ in
                    XCTFail("Started a download")
                    throw GalleryFetch.Failure.noFile
                })
                XCTFail("Unexpected file")
            } catch GalleryFetch.Failure.notFound {}
        }
    }

    func testLimitedAccessIsRecheckedAfterDownloadAndOnlyRevokedCopyRemoved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var access = GalleryAccess.full
        for id in ["removed", "retained"] {
            let folder = root.appendingPathComponent(id)
            let file = folder.appendingPathComponent("Clip.mov")
            do {
                let result = try await GalleryFetch.authorizedFile(for: id, access: { access }, lookup: { key -> String? in
                    XCTAssertEqual(key, id)
                    return access == .full || key == "retained" ? key : nil
                }) { key in
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try Data([1]).write(to: file)
                    access = .limited
                    return GalleryFetch.File(url: file, name: key)
                }
                XCTAssertEqual(id, "retained")
                XCTAssertEqual(try Data(contentsOf: result.url), Data([1]))
            } catch GalleryFetch.Failure.notFound {
                XCTAssertEqual(id, "removed")
                XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            }
        }
    }
}
