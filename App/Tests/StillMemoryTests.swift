import EditorCore
import Foundation
import XCTest
@testable import Editor

final class StillMemoryTests: XCTestCase {
    private func photo() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3]).write(to: url, options: .atomic)
        return url
    }

    func testReopenAtSamePathInvalidatesPixelsWithoutProbingWarmFrames() throws {
        let url = try photo()
        defer { try? FileManager.default.removeItem(at: url) }
        let memory = StillMemory<Int>(bytes: 1024)
        let preview = StillTicket()
        let first = try XCTUnwrap(memory.read(url, side: 1024, ticket: preview) { (1, 64) })
        try Data([3, 2, 1]).write(to: url, options: .atomic)
        for _ in 0..<600 {
            let warm = memory.read(url, side: 512, ticket: preview) { XCTFail("Unexpected decode"); return nil }
            XCTAssertTrue(warm === first)
        }
        let fresh = try XCTUnwrap(memory.read(url, side: 512, ticket: StillTicket()) { (2, 64) })
        XCTAssertEqual(fresh.bitmap, 2)
        XCTAssertNotEqual(fresh.revision, first.revision)
        XCTAssertTrue(memory.read(url, side: 512, ticket: preview) { nil } === fresh)
        try FileManager.default.removeItem(at: url)
        let missing = StillTicket()
        XCTAssertNil(memory.read(url, side: 512, ticket: missing) { (3, 64) })
        try Data([5]).write(to: url, options: .atomic)
        XCTAssertNil(memory.read(url, side: 512, ticket: missing) { (3, 64) })
        XCTAssertEqual(memory.read(url, side: 512, ticket: StillTicket()) { (3, 64) }?.bitmap, 3)
    }

    func testConcurrentPreviewAndExportShareColdRead() throws {
        let url = try photo()
        defer { try? FileManager.default.removeItem(at: url) }
        let memory = StillMemory<Int>(bytes: 1024)
        let count = Counter()
        DispatchQueue.concurrentPerform(iterations: 24) { _ in
            let result = memory.read(url, side: 512, ticket: StillTicket()) {
                count.increment()
                return (42, 64)
            }
            XCTAssertEqual(result?.bitmap, 42)
        }
        XCTAssertEqual(count.value, 1)
        XCTAssertEqual(memory.read(url, side: 2048, ticket: StillTicket()) { (43, 256) }?.bitmap, 43)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var total = 0
        func increment() { lock.withLock { total += 1 } }
        var value: Int { lock.withLock { total } }
    }

    func testClearOrReplacementDuringDecodeDoesNotPublishStalePixels() throws {
        let url = try photo()
        defer { try? FileManager.default.removeItem(at: url) }
        let memory = StillMemory<Int>(bytes: 1024)
        let ticket = StillTicket()
        let old = memory.read(url, side: 512, ticket: ticket) {
            memory.clear()
            return (1, 64)
        }
        XCTAssertEqual(old?.bitmap, 1)
        XCTAssertEqual(memory.read(url, side: 512, ticket: ticket) { (2, 64) }?.bitmap, 2)
        let replaced = memory.read(url, side: 1024, ticket: ticket) {
            do { try Data([4]).write(to: url, options: .atomic) } catch { XCTFail(error.localizedDescription) }
            return (3, 64)
        }
        XCTAssertNil(replaced)
        XCTAssertEqual(memory.read(url, side: 1024, ticket: ticket) { (4, 64) }?.bitmap, 4)
    }

    func testOversizedFinalStaysWarmUntilCleared() throws {
        let url = try photo()
        defer { try? FileManager.default.removeItem(at: url) }
        let memory = StillMemory<Int>(bytes: 512)
        let ticket = StillTicket()
        XCTAssertNotNil(memory.read(url, side: 4096, ticket: ticket) { (1, 1024) })
        XCTAssertEqual(memory.read(url, side: 4096, ticket: ticket) { nil }?.bitmap, 1)
        memory.clear()
        XCTAssertNil(memory.read(url, side: 4096, ticket: ticket) { nil })
    }

    func testPreviewBoundsSupersamplingWhileExportKeepsZoomDetail() {
        let budget = 128 * 1024 * 1024
        XCTAssertEqual(StillDecode.side(canvas: 8192, budget: budget, finalQuality: true), 8192)
        XCTAssertEqual(StillDecode.side(canvas: 1920, budget: budget, finalQuality: false), 3840)
        XCTAssertEqual(StillDecode.side(canvas: 3840, budget: budget, finalQuality: false), 4096)
        XCTAssertEqual(StillDecode.side(canvas: 3840, budget: budget, finalQuality: true), 7680)
        XCTAssertEqual(StillDecode.side(canvas: 3840, budget: budget / 2, finalQuality: false), 3840)
    }

    func testPhotoRevisionOnlyInvalidatesUnitsThatUseIt() throws {
        let url = try photo()
        defer { try? FileManager.default.removeItem(at: url) }
        var project = Project(name: "Photos", settings: ProjectSettings(width: 640, height: 360, frameRate: .fps30))
        let a = MediaItem(name: "A", kind: .image, fileName: url.lastPathComponent, duration: .zero)
        let b = MediaItem(name: "B", kind: .image, fileName: "b.jpg", duration: .zero)
        project.media = [a, b]
        let lane = project.videoTracks[0].id
        _ = try project.insert(media: a.id, inTrack: lane, at: .zero)
        _ = try project.insert(media: b.id, inTrack: lane, at: project.duration)
        let settings = RenderCacheSettings(width: 640, height: 360, salt: "test")
        func snapshot() -> PictureRevisions {
            PictureRevisions([a.fileName: MediaFileIdentity.readOnWorker(url)].compactMapValues { $0 })
        }
        let original = snapshot()
        let first = original.units(project, settings: settings)
        XCTAssertGreaterThanOrEqual(first.count, 2)
        XCTAssertEqual(first, snapshot().units(project, settings: settings))
        let pinned = original.units(project, settings: settings, hashing: { $0.start == .zero })
        XCTAssertEqual(pinned.first, first.first)
        XCTAssertEqual(pinned.last?.hash, "")
        try Data([1, 2, 3]).write(to: url, options: .atomic)
        XCTAssertFalse(original.matches(url))
        let second = snapshot().units(project, settings: settings)
        XCTAssertNotEqual(first.first?.hash, second.first?.hash)
        XCTAssertEqual(first.last, second.last)
        XCTAssertEqual(project.media, [a, b])
    }
}
