import EditorCore
import XCTest
@testable import Editor

/// Exporting the demo project for other editors, with its real media files.
final class OtherEditorExportTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("other-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func openDemo() async throws -> EditorModel {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        return model
    }

    func testZipHoldsTheFileAndEveryMediaFile() async throws {
        let model = try await openDemo()
        let result = try await model.exportForOtherEditor(format: .fcpxml, includeMedia: .all)
        XCTAssertEqual(result.url.pathExtension, "zip")
        let reader = try ZipReader(url: result.url, codec: CompressionZipCodec())
        let paths = reader.entries.map(\.path)
        let xmlPath = paths.first { $0.hasSuffix(".fcpxml") }
        XCTAssertNotNil(xmlPath)
        let used = await MainActor.run { model.rootProject.media.filter { $0.hasFile }.count }
        XCTAssertEqual(paths.filter { $0.contains("/Media/") }.count, used)
        // It reads back as the same timeline.
        let data = try reader.data(reader.entry(xmlPath ?? "")!)
        let back = try ProjectImporter.importProject(data: data, fileName: "x.fcpxml")
        let clips = await MainActor.run { model.rootProject.videoTracks.flatMap(\.clips).count }
        XCTAssertEqual(back.project.videoTracks.flatMap(\.clips).count, clips)
    }

    @MainActor
    func testBothXMLFormatsWarnAboutKeyframedColourWithNeutralBase() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        var project = try store.create(name: "Colour")
        let item = MediaItem(name: "Teal", kind: .video, fileName: "teal.mov",
                             duration: Time(seconds: 2), width: 640, height: 360, frameRate: .fps30)
        project.media.append(item)
        let clip = try project.insert(media: item.id, inTrack: project.tracks[0].id, at: .zero)
        try project.setColorKeyframing(.saturation, true, of: clip.id, at: .zero)
        try project.setColorValue(.saturation, 0, of: clip.id, at: Time(seconds: 1))
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        for format in [ExchangeFormat.fcpxml, .xmeml] {
            let result = try await model.exportForOtherEditor(format: format, includeMedia: .none)
            XCTAssertTrue(result.warnings.contains { $0.contains("Colour adjustments") && $0.contains(item.name) },
                          "Missing colour warning for \(format): \(result.warnings)")
        }
    }

    func testFCPXMLFadersApplyOnceToVolumeKeysAndStaticNeighbours() async throws {
        let duration = Time(seconds: 2)
        let item = MediaItem(name: "Host", kind: .audio, fileName: "host.m4a", duration: duration, hasAudio: true)
        var spoken = Clip(mediaID: item.id, start: .zero, duration: duration, volume: 0.6)
        spoken.keyframes.volume = [Keyframe(time: .zero, value: 1.2), Keyframe(time: duration, value: 0.4)]
        let plain = Clip(mediaID: item.id, start: duration, duration: duration, volume: 0.5)
        for gain in [0.0, 0.5, 2.0, 4.0] {
            for nested in [false, true] {
                var project = Project(name: "Interview", settings: .init(width: 1280, height: 720, frameRate: .fps30))
                project.media = [item]
                project.tracks = [Track(kind: .audio, name: "Guest", clips: [spoken, plain])]
                if nested {
                    _ = try project.nest(clipIDs: [spoken.id, plain.id])
                    project.nested[0].tracks[0].volume = gain
                } else {
                    project.tracks[0].volume = gain
                }
                let result = try await OtherEditorExporter.export(project, mediaFolder: root, format: .fcpxml,
                                                                  media: .none, handle: .zero, mediaBaseURL: nil) { _ in }
                let xml = try Data(contentsOf: result.url)
                let back = try ProjectImporter.importProject(data: xml, fileName: result.url.lastPathComponent).project
                let timeline: Project
                if nested {
                    let outer = back.tracks.flatMap(\.clips)
                    XCTAssertEqual(outer.count, 1)
                    let compound = try XCTUnwrap(outer.first)
                    XCTAssertTrue(back.isCompoundClip(compound))
                    timeline = try XCTUnwrap(back.focused(on: compound.mediaID))
                } else {
                    timeline = back
                }
                let clips = timeline.audioTracks.flatMap(\.clips).sorted { $0.start < $1.start }
                guard clips.count == 2 else { return XCTFail("Lost audio clips at gain \(gain), nested \(nested)") }
                // FCPXML writes silence at −96 dB and rounds decimal decibels.
                let peak = min(1.2 * gain, pow(10.0, 12.0 / 20.0))
                XCTAssertEqual(clips[0].volume, 0.6 * gain, accuracy: 0.00002)
                XCTAssertEqual(clips[0].keyframes.volume.count, 2)
                XCTAssertEqual(clips[0].volume(at: .zero), peak, accuracy: 0.00002)
                XCTAssertEqual(clips[0].volume(at: Time(seconds: 1)), (peak + 0.4 * gain) / 2, accuracy: 0.00002)
                XCTAssertEqual(clips[1].volume, 0.5 * gain, accuracy: 0.00002)
                XCTAssertEqual(result.warnings.contains { $0.contains("+12 dB") }, gain == 4)
            }
        }
    }

    func testTrimmedAndFileOnly() async throws {
        let model = try await openDemo()
        let edl = try await model.exportForOtherEditor(format: .edl, includeMedia: .none)
        XCTAssertEqual(edl.url.pathExtension, "edl")
        let text = try String(contentsOf: edl.url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("TITLE: "))
        let trimmed = try await model.exportForOtherEditor(format: .xmeml, includeMedia: .trimmed, handle: .zero)
        let reader = try ZipReader(url: trimmed.url, codec: CompressionZipCodec())
        XCTAssertTrue(reader.entries.contains { $0.path.hasSuffix(".xml") })
        XCTAssertTrue(reader.entries.contains { $0.path.contains("/Media/") })
    }
}
