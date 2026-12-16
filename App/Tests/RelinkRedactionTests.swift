import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class RelinkRedactionTests: XCTestCase {
    private func mute(_ item: MediaItem, in project: inout Project, stream: Int) throws {
        let word = TranscriptWord(text: "secret", start: Time(seconds: 0.2), duration: Time(seconds: 0.4))
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [word])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let streams = [item.id: [stream]]
        let hit = try XCTUnwrap(project.censorHits(files, cleanup: cleanup, sourceStreams: streams).first)
        try project.autoCensor(files, choices: [hit.id: .mute], cleanup: cleanup,
                               pitch: 880, level: 0.35, sourceStreams: streams)
    }

    func testSwappedMicAndTrackedBlurRequireReviewOnMainAndNestedTimelines() async throws {
        var project = Project(name: "Interview")
        var item = MediaItem(name: "Take", kind: .video, fileName: "take.mov", duration: Time(seconds: 3),
                             width: 320, height: 180, frameRate: .fps30, hasAudio: true)
        item.audioStreams = [.init(index: 0, trackID: 11), .init(index: 1, trackID: 22)]
        project.media = [item]
        let lane = try XCTUnwrap(project.tracks.firstIndex { $0.kind == .video })
        let clip = try project.insert(media: item.id, inTrack: project.tracks[lane].id, at: .zero, streams: .separate)
        var candidate = item
        candidate.fileName = "copy.mov"
        candidate.audioStreams = [.init(index: 0, trackID: 22), .init(index: 1, trackID: 11)]
        var mask = Mask(shape: .rectangle)
        mask.mode = .blur
        project.tracks[lane].clips[0].masks = [mask]
        let plain = try await EditorModel.relinkProposal(project, mediaID: item.id, file: candidate, start: nil)
        XCTAssertTrue(plain.1.isEmpty)
        project.tracks[lane].clips[0].masks[0].centerX.keyframes = [Keyframe(time: .zero, value: 0.1)]
        let face = try await EditorModel.relinkProposal(project, mediaID: item.id, file: candidate, start: nil)
        XCTAssertEqual(face.1.count, 1)
        XCTAssertTrue(face.1.first?.contains("Tracked masks") == true)
        try mute(item, in: &project, stream: 1)
        for nested in [false, true] {
            if nested { _ = try project.nest(clipIDs: [clip.id], name: "Scene") }
            let (_, warnings) = try await EditorModel.relinkProposal(project, mediaID: item.id, file: candidate, start: nil)
            XCTAssertEqual(warnings.count, 2)
            XCTAssertTrue(warnings.first?.contains("Audio tracks differ") == true)
            XCTAssertTrue(warnings.last?.contains("Tracked masks") == true)
            let (_, same) = try await EditorModel.relinkProposal(project, mediaID: item.id, file: item, start: nil)
            XCTAssertTrue(same.first?.contains("Auto censor") == true)
            XCTAssertFalse(same.contains { $0.contains("Audio tracks differ") })
        }
    }

    @MainActor
    func testOfflineFolderMatchWaitsForLocateAndRejectsChangedCandidate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Missing mic")
        let folder = store.mediaFolder(project.id)
        let moved = root.appendingPathComponent("Moved")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let file = moved.appendingPathComponent("Voice.m4a")
        try SampleMedia.makeTone(at: file, seconds: 2)
        let item = MediaItem(name: "Voice.m4a", kind: .audio, fileName: file.lastPathComponent, duration: Time(seconds: 1))
        project.media = [item]
        _ = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        try mute(item, in: &project, stream: 0)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let names = [item.id: item.name]
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let notes = try await model.relinkMatchingFiles(in: moved, names: names)
        XCTAssertTrue(notes.contains { $0.contains("Locate") })
        XCTAssertEqual(model.rootProject, project)
        let refused = await model.relink(mediaID: item.id, to: file) { warnings in
            XCTAssertTrue(warnings.contains { $0.contains("Auto censor") })
            return false
        }
        XCTAssertNil(refused)
        XCTAssertEqual(model.rootProject, project)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), files)
        let stale = await model.relink(mediaID: item.id, to: file) { _ in
            do {
                let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                let target = try XCTUnwrap(entries.first { !files.contains($0.lastPathComponent) })
                try Data(contentsOf: target).write(to: target, options: .atomic)
            } catch { XCTFail(error.localizedDescription) }
            return true
        }
        XCTAssertNil(stale)
        XCTAssertTrue(model.message?.contains("changed during review") == true)
        XCTAssertEqual(model.rootProject, project)
        XCTAssertNil(model.library.entry(item.id))
        model.message = nil
        let accepted = await model.relink(mediaID: item.id, to: file) { _ in true }
        XCTAssertNotNil(accepted)
        XCTAssertEqual(model.rootProject.tracks, project.tracks)
        XCTAssertNotEqual(model.rootProject.mediaItem(item.id)?.fileName, item.fileName)
        XCTAssertNotNil(model.library.entry(item.id))
    }
}
