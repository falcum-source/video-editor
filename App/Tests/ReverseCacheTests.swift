import Foundation
import XCTest
@testable import Editor

final class ReverseCacheTests: XCTestCase {
    func testBrokenMicCacheIsReplacedOnlyWithACompleteDraft() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("mic.caf")
        let writer = ReverseCacheWriter()
        try Data([1]).write(to: destination)
        let complete: (URL) -> Bool = { (try? Data(contentsOf: $0))?.count == 3 }
        do {
            try await writer.prepare(destination, valid: complete) { try Data([2]).write(to: $0) }
            XCTFail("Accepted a truncated draft")
        } catch CocoaError.fileReadCorruptFile {}
        XCTAssertEqual(try Data(contentsOf: destination), Data([1]))
        try await writer.prepare(destination, valid: complete) { try Data([3, 4, 5]).write(to: $0) }
        try await writer.prepare(destination, valid: complete) { _ in XCTFail("Rebuilt a complete cache") }
        XCTAssertEqual(try Data(contentsOf: destination), Data([3, 4, 5]))
        try Data([0]).write(to: destination)
        try await writer.prepare(destination, valid: complete) { draft in
            try Data([1, 2, 3]).write(to: draft)
            try Data([6, 7, 8]).write(to: destination, options: .atomic)
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data([6, 7, 8]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["mic.caf"])
    }

    func testConcurrentReadersShareOneCompletedMovie() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("reverse.mov")
        let writer = ReverseCacheWriter()
        try await withThrowingTaskGroup(of: Data.self) { group in
            for i in 0..<32 {
                group.addTask {
                    try await writer.prepare(destination) { draft in
                        XCTAssertEqual(draft.pathExtension, "mov")
                        try Data([0]).write(to: draft)
                        try await Task.sleep(nanoseconds: 20_000_000)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
                        try Data([1, UInt8(i)]).write(to: draft)
                        try Data().write(to: folder.appendingPathComponent("writer-\(i)"))
                    }
                    return try Data(contentsOf: destination)
                }
            }
            let first = try await group.next()
            let winner = try XCTUnwrap(first)
            XCTAssertEqual(winner.first, 1)
            for try await movie in group { XCTAssertEqual(movie, winner) }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.filter { $0.hasPrefix("writer-") }.count, 1)
        XCTAssertFalse(files.contains { $0.hasPrefix("making-") })
    }

    func testFailedAudioWriteCleansOnlyItsOwnDraftAndAllowsRetry() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("reverse.caf")
        let other = folder.appendingPathComponent("making-reverse.caf")
        try Data([5]).write(to: other)
        let writer = ReverseCacheWriter()
        do {
            try await writer.prepare(destination) { draft in
                try Data([0]).write(to: draft)
                throw CocoaError(.fileWriteOutOfSpace)
            }
            XCTFail("Accepted a partial file")
        } catch CocoaError.fileWriteOutOfSpace {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [other.lastPathComponent])
        try await writer.prepare(destination) { try Data([7]).write(to: $0) }
        XCTAssertEqual(try Data(contentsOf: destination), Data([7]))
        XCTAssertEqual(try Data(contentsOf: other), Data([5]))
    }
}
