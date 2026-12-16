import XCTest
@testable import EditorCore

final class ZipIntegrityTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    func testCancellationAfterFirstAndFinalChunkStopsWritingAndExtracting() async throws {
        let source = folder.appendingPathComponent("clip")
        let partial = folder.appendingPathComponent("partial")
        let url = folder.appendingPathComponent("archive")
        let output = folder.appendingPathComponent("output")
        let bytes = Data(repeating: 42, count: ZipWriter.chunk * 2 + 3)
        try bytes.write(to: source)
        let complete = try ZipWriter(url: url)
        try complete.add(path: "clip", file: source)
        try complete.finish()

        for cancelAt in [1, 3] {
            let writing = Task {
                let writer = try ZipWriter(url: partial)
                var callbacks = 0
                writer.progress = { _ in
                    callbacks += 1
                    if callbacks == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
                }
                do {
                    try writer.add(path: "clip", file: source)
                    XCTFail("Cancelled entry was accepted")
                } catch is CancellationError {}
                XCTAssertEqual(callbacks, cancelAt)
                XCTAssertThrowsError(try writer.finish()) { XCTAssertTrue($0 is CancellationError) }
            }
            try await writing.value
            XCTAssertThrowsError(try ZipReader(url: partial))
            let previous = Data("previous".utf8)
            if cancelAt == 3 { try previous.write(to: output) }
            let extracting = Task {
                let reader = try ZipReader(url: url)
                var callbacks = 0
                do {
                    try reader.extract(reader.entries[0], to: output) { _ in
                        callbacks += 1
                        if callbacks == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
                    }
                    XCTFail("Cancelled file was left in place")
                } catch is CancellationError {}
                XCTAssertEqual(callbacks, cancelAt)
            }
            try await extracting.value
            if cancelAt == 3 {
                XCTAssertEqual(try Data(contentsOf: output), previous)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            }
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".extract-") })
        }
        // A fresh attempt can still read the source.
        let reader = try ZipReader(url: url)
        try reader.extract(reader.entries[0], to: output)
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }

    func testZIP64BoundsAndStoredSizesAreCheckedBeforeSeekingOrAllocating() throws {
        let url = folder.appendingPathComponent("forced64.zip")
        let writer = try ZipWriter(url: url)
        writer.forceZip64 = true
        try writer.add(path: "a", data: Data([1, 2, 3]))
        try writer.finish()
        let bytes = try Data(contentsOf: url)
        let locator = bytes.count - 22 - 20
        let end = locator - 56
        let central = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4b, 0x01, 0x02]))).lowerBound
        let extra = central + 46 + 1 + 4
        // Locator, end length/count/directory range, then the entry's sizes and local header.
        for field in [locator + 8, end + 4, end + 32, end + 40, end + 48, extra, extra + 8, extra + 16] {
            var changed = bytes
            changed.replaceSubrange(field..<(field + 8), with: repeatElement(UInt8.max, count: 8))
            try changed.write(to: url)
            XCTAssertThrowsError(try ZipReader(url: url), "Field at offset \(field)") {
                guard case ZipError.damaged = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
        }

        var changed = bytes
        changed[extra] = 2 // stored entries cannot change size
        try changed.write(to: url)
        XCTAssertThrowsError(try ZipReader(url: url))
        changed = bytes
        changed[26] = 10 // local header name would place data inside the directory
        try changed.write(to: url)
        let reader = try ZipReader(url: url)
        XCTAssertThrowsError(try reader.data(reader.entries[0]))
    }

    func testMutableEntryAndOversizedNameCannotBypassBounds() throws {
        let url = folder.appendingPathComponent("ordinary.zip")
        let writer = try ZipWriter(url: url)
        XCTAssertThrowsError(try writer.add(path: String(repeating: "a", count: 65_536), data: Data()))
        let bytes = Data(repeating: 7, count: ZipWriter.chunk + 10)
        try writer.add(path: "clip", data: bytes)
        try writer.finish()
        let reader = try ZipReader(url: url)
        reader.inflateLimit = UInt64.max
        let entry = try XCTUnwrap(reader.entries.first)
        XCTAssertEqual(try reader.data(entry), bytes)
        var bad = entry
        bad.localHeaderOffset = UInt64.max
        XCTAssertThrowsError(try reader.data(bad))
        bad = entry
        bad.compressedSize = UInt64.max
        XCTAssertThrowsError(try reader.data(bad))
        bad = entry
        bad.method = ZipMethod.deflate.rawValue
        bad.uncompressedSize = UInt64.max
        XCTAssertThrowsError(try reader.data(bad))
    }
}
