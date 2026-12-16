#if DEBUG
import Foundation
import XCTest
@testable import Editor

final class ReverseQueueTests: XCTestCase {
    private func wait(_ condition: () async throws -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while !(try await condition()) {
            guard ContinuousClock.now < limit else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func cancelled(_ task: Task<Void, Error>) async throws {
        task.cancel()
        do {
            try await task.value
            XCTFail("Work completed after cancellation")
        } catch is CancellationError {}
    }

    func testReopenAfterRunningAndWaitingCancellationWithFailure() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = ReverseCacheWriter()
        let a = folder.appendingPathComponent("first.mov")
        let b = folder.appendingPathComponent("second.mov")
        let started = folder.appendingPathComponent("started")
        let drained = folder.appendingPathComponent("drained")
        let first = Task {
            try await writer.prepare(a) { url in
                try Data([0]).write(to: url)
                try Data().write(to: started)
                do { try await Task.sleep(nanoseconds: 5_000_000_000) }
                catch {
                    try Data().write(to: drained)
                    // Even an encoder finishing successfully while cancelled
                    // mustn't install its now unclaimed result.
                }
            }
        }
        try await wait { FileManager.default.fileExists(atPath: started.path) }
        for _ in 0..<12 {
            let queued = Task { try await writer.prepare(b) { _ in XCTFail("Cancelled queue entry started") } }
            try await wait { await writer.clientCount(b) == 1 }
            try await cancelled(queued)
        }
        // A microphone or warm video cache hit never waits for the video slot.
        let sound = folder.appendingPathComponent("mic.caf")
        try await writer.prepare(sound) { try Data([8]).write(to: $0) }
        let warm = folder.appendingPathComponent("warm.mov")
        try Data([4]).write(to: warm)
        try await writer.prepare(warm, valid: { _ in true }) { _ in XCTFail("Rebuilt existing movie") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: drained.path))

        let failure = Task {
            try await writer.prepare(b) { _ in
                XCTAssertTrue(FileManager.default.fileExists(atPath: drained.path))
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        try await wait { await writer.clientCount(b) == 1 }
        try await cancelled(first)
        try await writer.prepare(a) { draft in
            XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
            try Data([1]).write(to: draft)
        }
        do {
            try await failure.value
            XCTFail("Lost a terminal encoder error")
        } catch CocoaError.fileWriteOutOfSpace {}
        XCTAssertEqual(try Data(contentsOf: a), Data([1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix("making-") })
    }

    func testClosingEditorKeepsExportSubscriptionAlive() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = ReverseCacheWriter()
        let dest = folder.appendingPathComponent("shared.mov")
        let editor = Task {
            try await writer.prepare(dest) { draft in
                try await self.wait { await writer.clientCount(dest) == 2 }
                try Data([9]).write(to: draft)
                try await self.wait { await writer.clientCount(dest) == 1 }
            }
        }
        try await wait { await writer.clientCount(dest) == 1 }
        let export = Task { try await writer.prepare(dest) { _ in XCTFail("Duplicate encoder") } }
        try await wait {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix("making-") }
        }
        try await cancelled(editor)
        try await export.value
        XCTAssertEqual(try Data(contentsOf: dest), Data([9]))
    }
}
#endif
