import EditorCore
import XCTest
@testable import Editor

final class TimelineHandoffTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testOneFileCannotSilentlyRelinkTwoCutsWithDifferentExtensions() async throws {
        let a = MediaItem(name: "A", kind: .video, fileName: "", duration: Time(seconds: 1))
        var b = a
        b.id = UUID()
        let camera = root.appendingPathComponent("Camera 1.mov", isDirectory: false)
        try Data([1]).write(to: camera)
        let index = try RelinkFolderIndex(root)
        let exact = index.matches(missing: [a, b], names: [a.id: "Camera 1.MOV", b.id: "Camera 1.MXF"])
        XCTAssertEqual(exact[a.id], .unique(camera))
        XCTAssertEqual(exact[b.id], .ambiguous)
        for names in [[a.id: "camera 1.mov", b.id: "CAMERA 1.MOV"], [a.id: "Camera 1", b.id: "Camera 1.mp4"]] {
            let tied = index.matches(missing: [a, b], names: names)
            XCTAssertEqual(tied[a.id], .ambiguous)
            XCTAssertEqual(tied[b.id], .ambiguous)
        }
        var other = root
        for _ in 0..<RelinkFolderIndex.maxDepth { other.appendPathComponent("other") }
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data([2]).write(to: other.appendingPathComponent(camera.lastPathComponent))
        let incomplete = try RelinkFolderIndex(root)
        XCTAssertTrue(incomplete.stoppedEarly)
        XCTAssertTrue(incomplete.matches(missing: [a], names: [a.id: camera.lastPathComponent]).isEmpty)
    }

    func testMicAndAngleReviewIncludesNestedClipsAndTimelineOnly() async throws {
        var project = Project(name: "Interview")
        var item = MediaItem(name: "A", kind: .video, fileName: "A.mov", duration: Time(seconds: 3), hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 5), MediaAudioStream(index: 1, trackID: 13)]
        var b = item
        b.id = UUID()
        b.fileName = "B.mov"
        project.media = [item, b]
        let multicam = try project.createMulticam(media: [item.id, b.id], sync: .start)
        _ = try project.insert(media: multicam, inTrack: project.videoTracks[0].id, at: .zero)
        for format in [ExchangeFormat.fcpxml, .xmeml, .edl] {
            var copy = project
            var review = ExchangeReview()
            review.prepare(&copy, format: format)
            for mode in [ArchiveMediaMode.none, .trimmed, .all] {
                let warning = try XCTUnwrap(review.disclosure(media: mode, referencesFiles: true))
                XCTAssertTrue(warning.contains("Microphone choices"))
                XCTAssertTrue(warning.contains("Multicam switching"))
            }
        }
    }

    func testSameNamedHandoffsKeepIndependentXMLAndZipBytes() async throws {
        func share(_ name: String, mode: ArchiveMediaMode) async throws -> OtherEditorExport {
            var project = Project(name: "Handoff")
            let item = MediaItem(name: name, kind: .video, fileName: "asset.mov", duration: Time(seconds: 2))
            project.media = [item]
            _ = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
            return try await OtherEditorExporter.export(project, mediaFolder: root, format: .fcpxml, media: mode,
                                                         handle: .zero, mediaBaseURL: nil) { _ in }
        }
        try Data([1, 2]).write(to: root.appendingPathComponent("asset.mov"))
        for mode in [ArchiveMediaMode.none, .all] {
            let first = try await share("R&D", mode: mode)
            defer { try? FileManager.default.removeItem(at: first.url.deletingLastPathComponent()) }
            let bytes = try Data(contentsOf: first.url)
            let second = try await share("Other", mode: mode)
            defer { try? FileManager.default.removeItem(at: second.url.deletingLastPathComponent()) }
            XCTAssertNotEqual(first.url, second.url)
            XCTAssertEqual(first.url.lastPathComponent, second.url.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: first.url), bytes)
            XCTAssertNotEqual(try Data(contentsOf: second.url), bytes)
        }
    }
}
