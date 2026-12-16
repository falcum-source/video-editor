#if DEBUG
import EditorCore
import XCTest
@testable import Editor

final class DemoFixtureTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testOnlyDemoAndHostedTestsEnableReuse() {
        XCTAssertNil(SampleMedia.demoCacheDirectory(arguments: [], environment: [:]))
        XCTAssertNil(SampleMedia.demoCacheDirectory(arguments: ["-demoSpeakers"],
                                                    environment: ["XCTestConfigurationFilePath": ""]))
        XCTAssertNotNil(SampleMedia.demoCacheDirectory(arguments: ["-demo"], environment: [:]))
        XCTAssertNotNil(SampleMedia.demoCacheDirectory(arguments: [], environment: ["XCTestConfigurationFilePath": "tests"]))
    }

    func testColdAndWarmImportsHaveIdenticalBytesButIndependentFiles() async throws {
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        for ext in ["mp4", "m4a"] {
            let cache = root.appendingPathComponent("cache." + ext)
            let input = root.appendingPathComponent("source." + ext)
            func generate() async throws {
                if ext == "mp4" {
                    try await SampleMedia.makeVideo(at: input, width: 320, height: 180, seconds: 0.5, color: SampleMedia.demoRed)
                } else {
                    try SampleMedia.makeTone(at: input, seconds: 0.5)
                }
            }
            let uncached = try await SampleMedia.demoInput(at: input, cache: nil, name: "Uncached",
                                                           library: library, generate: generate)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
            let cold = try await SampleMedia.demoInput(at: input, cache: cache, name: "Cold",
                                                       library: library, generate: generate)
            let bytes = try Data(contentsOf: library.url(cold))
            XCTAssertFalse(bytes.isEmpty)
            XCTAssertEqual(try Data(contentsOf: cache), bytes)
            XCTAssertNotEqual(cold.id, uncached.id)
            XCTAssertEqual(uncached.kind, cold.kind)
            XCTAssertEqual(uncached.duration, cold.duration)
            XCTAssertEqual(uncached.width, cold.width)
            XCTAssertEqual(uncached.height, cold.height)
            XCTAssertEqual(uncached.hasAudio, cold.hasAudio)
            try FileManager.default.removeItem(at: input)
            let warm = try await SampleMedia.demoInput(at: input, cache: cache, name: "Warm", library: library) {
                XCTFail("A cached input must bypass encoding")
                throw SampleMedia.Failure.cannotWrite
            }
            XCTAssertNotEqual(uncached.id, warm.id)
            XCTAssertNotEqual(cold.id, warm.id)
            XCTAssertNotEqual(cold.fileName, warm.fileName)
            XCTAssertEqual(warm.name, "Warm")
            XCTAssertEqual(cold.kind, warm.kind)
            XCTAssertEqual(cold.duration, warm.duration)
            try Data([0]).write(to: library.url(cold))
            XCTAssertEqual(try Data(contentsOf: library.url(warm)), bytes)
            XCTAssertEqual(try Data(contentsOf: cache), bytes)
        }
    }

    func testConcurrentColdImportsAndDamagedCacheRecovery() async throws {
        let original = root.appendingPathComponent("source.m4a")
        try SampleMedia.makeTone(at: original, seconds: 0.5)
        let bytes = try Data(contentsOf: original)
        let cache = root.appendingPathComponent("tone.m4a")
        let media = root.appendingPathComponent("Media")
        try Data([1, 2, 3]).write(to: cache)
        let scratch = root.appendingPathComponent("Scratch")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let items = try await withThrowingTaskGroup(of: MediaItem.self) { group in
            for i in 0..<6 {
                group.addTask {
                    let file = scratch.appendingPathComponent("\(i).m4a")
                    defer { try? FileManager.default.removeItem(at: file) }
                    return try await SampleMedia.demoInput(at: file, cache: cache, name: "Tone",
                                                           library: MediaLibrary(folder: media)) {
                        try bytes.write(to: file)
                    }
                }
            }
            var items: [MediaItem] = []
            for try await item in group { items.append(item) }
            return items
        }
        XCTAssertEqual(Set(items.map(\.id)).count, 6)
        XCTAssertEqual(Set(items.map(\.fileName)).count, 6)
        XCTAssertEqual(try Data(contentsOf: cache), bytes)
        for item in items {
            XCTAssertEqual(try Data(contentsOf: media.appendingPathComponent(item.fileName)), bytes)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: media.path).count, 6)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    func testCancelledWriterCannotPublishOrImport() async throws {
        let input = root.appendingPathComponent("partial.mp4")
        let cache = root.appendingPathComponent("cache.mp4")
        let media = root.appendingPathComponent("Media")
        let task = Task {
            try await SampleMedia.demoInput(at: input, cache: cache, name: "Cancelled", library: MediaLibrary(folder: media)) {
                try Data([1]).write(to: input)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: media.path))
    }
}
#endif
