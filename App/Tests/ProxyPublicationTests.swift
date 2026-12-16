import EditorCore
import Foundation
import XCTest
@testable import Editor

final class ProxyPublicationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let id = UUID()

    private var destination: URL {
        root.appendingPathComponent(ProxyCacheKey.fileName(mediaID: id, fileName: "source.mov", byteCount: 20))
    }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testSecondWindowCannotMutatePublishedProxyThroughItsOpenWriter() throws {
        let a = ProxyPublication(destination), b = ProxyPublication(destination)
        defer { a.discard(); b.discard() }
        XCTAssertNotEqual(a.partial, b.partial)
        let complete = Data("complete".utf8)
        try complete.write(to: a.partial)
        try Data("incomplete".utf8).write(to: b.partial)
        let writer = try FileHandle(forWritingTo: b.partial)
        try writer.seekToEnd()
        XCTAssertTrue(a.publish())
        let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(destination))
        try writer.write(contentsOf: Data([1, 2, 3]))
        try writer.close()
        XCTAssertTrue(b.publish())
        XCTAssertEqual(MediaFileIdentity.readOnWorker(destination), revision)
        XCTAssertEqual(try Data(contentsOf: destination), complete)
    }

    func testCancelledWindowLeavesOtherWritersAndRestartDetectionIntact() throws {
        let a = ProxyPublication(destination), b = ProxyPublication(destination)
        defer { a.discard(); b.discard() }
        let name = a.partial.lastPathComponent
        XCTAssertTrue(ProxyCacheKey.isPartial(name))
        XCTAssertTrue(ProxyCacheKey.belongs(name, to: id))
        XCTAssertEqual(ProxyCacheKey.mediaID(of: name), id)
        XCTAssertTrue(ProxyPublication.belongsToCurrentProcess(name))
        let previous = ProxyCacheKey.partialName(destination.lastPathComponent)
        XCTAssertFalse(ProxyPublication.belongsToCurrentProcess(previous))
        let complete = Data([7, 8])
        try complete.write(to: a.partial)
        try Data([3]).write(to: b.partial)
        b.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(a.publish())
        XCTAssertEqual(try Data(contentsOf: destination), complete)
    }
}
