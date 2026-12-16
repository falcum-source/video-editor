import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class ReverseTrackTests: XCTestCase {
    func testChangedTrackIDsCannotReuseUnverifiedOrOtherMicrophoneFiles() {
        let base = URL(fileURLWithPath: "/Media/take-reversed.caf")
        let first = ReversedMedia.audioURL(base, stream: 0, sourceTrackID: 11)
        let second = ReversedMedia.audioURL(base, stream: 1, sourceTrackID: 22)
        XCTAssertNotEqual(first, base)
        XCTAssertNotEqual(second.lastPathComponent, "take-reversed-s2.caf")
        XCTAssertNotEqual(first, ReversedMedia.audioURL(base, stream: 0, sourceTrackID: 22))
        XCTAssertNotEqual(second, ReversedMedia.audioURL(base, stream: 1, sourceTrackID: 11))
        XCTAssertNotEqual(first, ReversedMedia.audioURL(base, stream: 1, sourceTrackID: 11))

        var item = MediaItem(name: "Take", kind: .audio, fileName: "take.mov", duration: Time(seconds: 2))
        XCTAssertTrue(item.matchesAudioTrackIDs([11, 22]))
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 11), MediaAudioStream(index: 1, trackID: 22)]
        XCTAssertFalse(item.matchesAudioTrackIDs([22, 11]))
        XCTAssertFalse(item.matchesAudioTrackIDs([11]))
        XCTAssertTrue(item.matchesAudioTrackIDs([11, 22]))
        item.audioStreams?[1].trackID = 0
        XCTAssertTrue(item.matchesAudioTrackIDs([11, 33]))
        XCTAssertFalse(item.matchesAudioTrackIDs([22, 33]))
    }

    @MainActor
    func testReopenedTracksInvalidateAnInstalledAndAnInFlightReverseCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Live")
        let item = MediaItem(name: "Take", kind: .audio, fileName: "take.mov", duration: Time(seconds: 1))
        project.media = [item] // No stream metadata yet. Validate the actual tracks.
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        let original = try ReviewedAudioFixture.install([11, 22], for: item, in: model)
        defer { withExtendedLifetime(original) {} }
        var copy = ReversedMedia.Copy(video: nil, audio: nil, assets: [])
        copy.sourceTrackIDs = [11, 22]
        XCTAssertTrue(model.library.installReversed(copy, for: item))
        XCTAssertNotNil(model.library.reversed.entry(item.id))
        let replacement = try ReviewedAudioFixture.install([22, 11], for: item, in: model)
        defer { withExtendedLifetime(replacement) {} }
        XCTAssertNil(model.library.reversed.entry(item.id))
        XCTAssertFalse(model.library.installReversed(copy, for: item))
        XCTAssertNil(model.library.reversed.entry(item.id))
    }

    @MainActor
    func testReopenedSameTrackRevisionRejectsAlreadyInstalledAndInFlightReverseAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let source = root.appendingPathComponent("take.m4a")
        try SampleMedia.makeTone(at: source, seconds: 1, frequency: 440)
        let item = try await library.importFile(at: source)
        let original = try XCTUnwrap(library.entry(item.id))
        var copy = ReversedMedia.Copy(video: nil, audio: original.audio, assets: [original.asset])
        copy.sourceRevision = try XCTUnwrap(original.fileIdentity)
        copy.sourceTrackIDs = original.streams.map { Int($0.trackID) }
        XCTAssertTrue(library.installReversed(copy, for: item))

        try SampleMedia.makeTone(at: library.url(item), seconds: 1, frequency: 880)
        let fresh = await library.prepare(item)
        XCTAssertNotEqual(fresh.fileIdentity, original.fileIdentity)
        XCTAssertEqual(fresh.streams.map { Int($0.trackID) }, copy.sourceTrackIDs)
        library.install(fresh, for: item.id)
        XCTAssertNil(library.reversed.entry(item.id))
        XCTAssertFalse(library.installReversed(copy, for: item))
    }

    @MainActor
    func testSamePathMismatchDoesNotWriteAReverseCAF() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        var project = try store.create(name: "Replacement")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = root.appendingPathComponent("Mic.m4a")
        try SampleMedia.makeTone(at: source, seconds: 1)
        var item = try await library.importFile(at: source)
        let actual = try XCTUnwrap(item.audioStreams?.first?.trackID)
        item.audioStreams?[0].trackID = actual == 11 ? 22 : 11
        project.media = [item]
        let clip = try project.insert(media: item.id, inTrack: project.audioTracks[0].id, at: .zero)
        _ = try project.setReversed(clip.id, true)
        let model = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release() }
        await model.open()
        await model.waitForReversedMedia()
        let revision = try XCTUnwrap(library.entry(item.id)?.fileIdentity)
        let base = MediaDerivativeKey.reversed(item, revision: revision, mediaFolder: library.folder).audio
        let caf = ReversedMedia.audioURL(base, stream: 0, sourceTrackID: actual)
        XCTAssertFalse(FileManager.default.fileExists(atPath: caf.path))
        XCTAssertNil(model.library.reversed.entry(item.id))
        XCTAssertThrowsError(try model.validateExportSources(project, range: clip.range, video: false, audio: true))
    }
}
