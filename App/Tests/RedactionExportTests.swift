import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class RedactionExportTests: XCTestCase {
    @MainActor
    func testSilentAndMutedExportsVerifyMaskedVideoWithoutRequiringHiddenPictures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Masked interview")
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        let file = root.appendingPathComponent("shot.mov")
        try await SampleMedia.makeVideo(at: file, width: 160, height: 90, seconds: 1, color: SampleMedia.demoRed)
        let item = try await model.library.importFile(at: file)
        project.media = [item]
        let lane = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .video })
        let clip = try project.insert(media: item.id, inTrack: project.tracks[lane].id, at: .zero)
        var mask = Mask(shape: .rectangle)
        mask.mode = .blur
        mask.centerX.keyframes = [Keyframe(time: .zero, value: 0.1)]
        project.tracks[lane].clips[0].masks = [mask]
        project.tracks[lane].clips[0].muted = true
        let mixed = try model.validateExportSources(project, range: clip.range, video: true, audio: true)
        XCTAssertTrue(mixed.inputs.isEmpty)
        XCTAssertNotNil(mixed.pictureOnly)
        let sound = try model.validateExportSources(project, range: clip.range, video: false, audio: true)
        XCTAssertNil(sound.pictureOnly)
        let silent = try model.validateExportSources(project, range: clip.range, video: true, audio: false)
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: model.library, filler: nil, exportAudio: silent))
        var settings = ExportSettings()
        settings.audio = .none
        let output = root.appendingPathComponent("silent.mp4")
        let request = ExportFormats.request(built, try settings.resolved(for: project), to: output)
        let checks = try XCTUnwrap(request.audioSources)
        XCTAssertTrue(checks.inputs.isEmpty)
        try await checks.verify()

        project.tracks[lane].hidden = true
        let hidden = try model.validateExportSources(project, range: clip.range, video: true, audio: false)
        XCTAssertNil(hidden.pictureOnly)
        let url = model.library.url(item)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        try await hidden.verify()
        try await sound.verify()
        do {
            try await ExportRenderer(request).run()
            XCTFail("Published a replacement picture using stale masks")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("tracked masks"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
        for sources in [mixed, checks] {
            do {
                try await sources.verify()
                XCTFail("Accepted old mask coordinates on a replacement recording")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("tracked masks"))
            }
        }
    }
}
