import AVFoundation
import CoreImage
import EditorCore
import XCTest
@testable import Editor

final class WorkspaceSourcePlaybackTests: XCTestCase {
    @MainActor
    func testNativeCutContainsOnlyMarkedPicturesOrSelectedSoundAndRejectsReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tone = root.appendingPathComponent("Song.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 2)
        let movie = root.appendingPathComponent("Movie.mov")
        try await SampleMedia.makeVideo(at: movie, width: 128, height: 96, seconds: 2, color: SampleMedia.demoRed)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let rate = FrameRate.ntsc30
        let marks = TimeRange(start: rate.time(ofFrame: 5), end: rate.time(ofFrame: 27))
        for file in [movie, tone] {
            let media = try await library.importFile(at: file)
            let entry = try XCTUnwrap(library.entry(media.id))
            let video = media.kind == .video
            let plan = try WorkspaceSourcePlan(media: media, rate: rate, marks: marks, cursor: 9,
                                               stream: video ? nil : 0, trackIDs: entry.streams.map { Int($0.trackID) },
                                               censored: false)
            let cut = try await WorkspaceSourcePlayback.composition(plan, from: entry, video: video)
            XCTAssertFalse(cut.silentRange)
            let tracks = try await cut.asset.load(.tracks)
            XCTAssertEqual(tracks.count, 1)
            let track = try XCTUnwrap(tracks.first as? AVCompositionTrack)
            XCTAssertEqual(track.mediaType, video ? .video : .audio)
            let segment = try XCTUnwrap(track.segments.first { !$0.isEmpty })
            let original = try XCTUnwrap(video ? entry.video : entry.audio(stream: 0))
            XCTAssertEqual(segment.sourceTrackID, original.trackID)
            XCTAssertEqual(segment.timeMapping.source.duration.seconds, plan.range.duration.cm.seconds, accuracy: 0.001)
            if video {
                let rotated = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 96, ty: 0)
                let portrait = MediaLibrary.Loaded(asset: entry.asset, video: original, audio: nil,
                                                   naturalSize: entry.naturalSize, preferredTransform: rotated,
                                                   length: entry.length, fileIdentity: entry.fileIdentity)
                let preview = try await WorkspaceSourcePlayback.composition(plan, from: portrait, video: true)
                let tracks = try await preview.asset.load(.tracks)
                let picture = try XCTUnwrap(tracks.first)
                let transform = try await picture.load(.preferredTransform)
                let reader = try FrameReader(asset: entry.asset, track: original, naturalSize: entry.naturalSize,
                                             preferredTransform: rotated, longSide: 640, context: CIContext())
                XCTAssertEqual(transform, rotated)
                XCTAssertEqual(portrait.sourcePixels, CGSize(width: 96, height: 128))
                XCTAssertEqual(reader.uprightSize, portrait.sourcePixels)
            } else {
                XCTAssertNil(entry.sourcePixels)
                XCTAssertGreaterThanOrEqual(segment.timeMapping.source.start, plan.range.start.cm)
                XCTAssertLessThanOrEqual(segment.timeMapping.source.end, plan.range.end.cm)
            }
            let verification = WorkspaceSourceVerification()
            let asset = ObjectIdentifier(entry.asset)
            await verification.verify(media: media.id, asset: asset, library: library)
            XCTAssertEqual(verification.state, .ready(asset))
            verification.clear()
            try Data(contentsOf: file).write(to: library.url(media), options: .atomic)
            await verification.verify(media: media.id, asset: asset, library: library)
            XCTAssertEqual(verification.state, .changed)
            do {
                _ = try await WorkspaceSourcePlayback.composition(plan, from: entry, video: video)
                XCTFail("Accepted replaced recording")
            } catch WorkspaceSourcePlan.Failure.changed {}
        }
    }

    @MainActor
    func testSourcePreparationYieldsToProgramHistoryAndClose() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("Projects"))
        var project = try store.create(name: "Audition")
        let tone = root.appendingPathComponent("Source.m4a")
        try SampleMedia.makeTone(at: tone, seconds: 2)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let song = try await library.importFile(at: tone)
        project.media = [song]
        _ = try project.insert(media: song.id, inTrack: project.audioTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.open()
        let playback = WorkspaceSourcePlayback()
        let timeline = try XCTUnwrap(model.player.player.currentItem)
        func begin() {
            playback.start(model: model, media: song.id, marks: TimeRange(start: .zero, duration: Time(seconds: 1)),
                           cursor: 0, stream: 0) { _ in XCTFail("A cancelled preparation must not move the cursor") }
            XCTAssertEqual(playback.state, .preparing)
        }
        begin()
        model.player.play()
        XCTAssertEqual(playback.state, .idle)
        model.player.pause()
        begin()
        model.player.seek(to: Time(seconds: 0.5))
        XCTAssertEqual(playback.state, .idle)
        XCTAssertTrue(model.player.player.currentItem === timeline)
        begin()
        XCTAssertTrue(model.edit("Rename") { $0.name = "Second take" })
        XCTAssertEqual(playback.state, .idle)
        begin()
        model.close()
        XCTAssertEqual(playback.state, .idle)
    }

    @MainActor
    func testOneFrameAfterMicEndsStillHasPictureWithoutAnotherTrack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let video = root.appendingPathComponent("Video.mov")
        let mic = root.appendingPathComponent("Mic.m4a")
        try await SampleMedia.makeVideo(at: video, width: 128, height: 96, seconds: 2, color: SampleMedia.demoRed)
        try SampleMedia.makeTone(at: mic, seconds: 1)
        let movie = AVMutableComposition()
        for (url, type) in [(video, AVMediaType.video), (mic, .audio)] {
            let asset = AVURLAsset(url: url)
            let inputs = try await asset.loadTracks(withMediaType: type)
            let input = try XCTUnwrap(inputs.first)
            let range = try await input.load(.timeRange)
            let track = try XCTUnwrap(movie.addMutableTrack(withMediaType: type,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid))
            try track.insertTimeRange(range, of: input, at: .zero)
        }
        let file = root.appendingPathComponent("Short mic.mov")
        let writer = try XCTUnwrap(AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetPassthrough))
        writer.outputURL = file
        writer.outputFileType = .mov
        await writer.export()
        XCTAssertEqual(writer.status, .completed)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let media = try await library.importFile(at: file)
        let entry = try XCTUnwrap(library.entry(media.id))
        let rate = FrameRate.fps30
        let marks = TimeRange(start: rate.time(ofFrame: 45), duration: rate.frame)
        let plan = try WorkspaceSourcePlan(media: media, rate: rate, marks: marks, cursor: 45, stream: 0,
                                           trackIDs: entry.streams.map { Int($0.trackID) }, censored: false)
        let cut = try await WorkspaceSourcePlayback.composition(plan, from: entry, video: true)
        XCTAssertTrue(cut.silentRange)
        let tracks = try await cut.asset.load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video])
    }
}
