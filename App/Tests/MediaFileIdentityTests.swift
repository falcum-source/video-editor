import EditorCore
import Foundation
import XCTest
@testable import Editor

final class MediaFileIdentityTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testSamePathSizeAndDateCannotHideReplacement() async throws {
        let file = directory.appendingPathComponent("source.mov")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        func replace(_ byte: UInt8) throws {
            try Data(repeating: byte, count: 1024).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        try replace(1)
        let first = await MediaFileIdentity.read(file)
        XCTAssertNotNil(first)
        _ = try Data(contentsOf: file)
        let unchanged = await MediaFileIdentity.read(file)
        XCTAssertEqual(first, unchanged)
        try replace(2)
        let second = await MediaFileIdentity.read(file)
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first, second)
        try FileManager.default.removeItem(at: file)
        let deleted = await MediaFileIdentity.read(file)
        XCTAssertNil(deleted)
    }

    func testInPlaceWriteAndUnsafeFileKinds() async throws {
        let file = directory.appendingPathComponent("source.mov")
        try Data([0]).write(to: file)
        let before = await MediaFileIdentity.read(file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data([1, 2]))
        try handle.close()
        let after = await MediaFileIdentity.read(file)
        XCTAssertNotNil(after)
        XCTAssertNotEqual(before, after)
        let link = directory.appendingPathComponent("alias.mov")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let alias = await MediaFileIdentity.read(link)
        let folder = await MediaFileIdentity.read(directory)
        XCTAssertNil(alias)
        XCTAssertNil(folder)
    }

    @MainActor
    func testAuditionRechecksSavedMicEvenWhenTheWordsMatch() async throws {
        let original = TranscriptStore(folder: directory)
        let id = UUID()
        let word = TranscriptWord(text: "guest", start: .zero, duration: Time(seconds: 1))
        let transcript = Transcript(mediaID: id, locale: "en", words: [word])
        try original.save(transcript, streams: [1])
        try await original.checkForAudition(id)
        let other = TranscriptStore(folder: directory)
        try other.save(transcript, streams: [0])
        do {
            try await original.checkForAudition(id)
            XCTFail("Audition allowed a stale microphone selection")
        } catch {
            XCTAssertEqual(original.sourceStreams(id), [1])
            XCTAssertEqual(other.sourceStreams(id), [0])
        }
    }

    #if canImport(Darwin)
    func testWatchingStopsOnDeletionAndDoesNotAttachToReplacement() async throws {
        let file = directory.appendingPathComponent("source.mov")
        try Data([0]).write(to: file)
        let loaded = await MediaFileIdentity.read(file)
        let identity = try XCTUnwrap(loaded)
        let changed = expectation(description: "Audition source removed")
        changed.assertForOverFulfill = false
        let watch = await identity.watch(file) { changed.fulfill() }
        XCTAssertNotNil(watch)
        defer { withExtendedLifetime(watch) {} }
        try FileManager.default.removeItem(at: file)
        await fulfillment(of: [changed], timeout: 3)
        try Data([1]).write(to: file)
        let stale = await identity.watch(file) { XCTFail("Attached to another recording") }
        XCTAssertNil(stale)
    }
    #endif
}
