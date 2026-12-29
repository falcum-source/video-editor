import AVFoundation
import EditorCore
import ImageIO
import XCTest
@testable import Editor

/// Stills, frames, animated pictures and the text tracks of a video export, on the demo project (1280 × 720, 9 s).
@MainActor
final class ExportExtrasTests: XCTestCase {
    nonisolated(unsafe) private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-extras-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeModel() async throws -> EditorModel {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = EditorModel(project: project, store: store)
        await model.open()
        return model
    }

    private func pixelSize(_ url: URL) throws -> (width: Int, height: Int, frames: Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return (image.width, image.height, CGImageSourceGetCount(source))
    }

    func testStillAtProjectAndChosenSize() async throws {
        let model = try await makeModel()
        defer { model.close() }
        let full = try await model.exportStill(at: Time(seconds: 1), settings: StillExportSettings(format: .png))
        let a = try pixelSize(full)
        XCTAssertEqual([a.width, a.height], [1280, 720])
        let small = try await model.exportStill(at: Time(seconds: 1), settings: StillExportSettings(
            format: .jpeg, resolution: .custom(width: 640, height: 0), quality: 0.8))
        let b = try pixelSize(small)
        XCTAssertEqual([b.width, b.height], [640, 360])
        XCTAssertEqual(small.pathExtension, "jpg")
        // HEIC where the device writes it.
        if model.stillFormats.contains(.heic) {
            let heic = try await model.exportStill(at: Time(seconds: 8.9), settings: StillExportSettings(format: .heic))
            XCTAssertEqual(try pixelSize(heic).width, 1280)
        }
    }

    func testFramesAndContactSheet() async throws {
        let model = try await makeModel()
        defer { model.close() }
        let settings = FrameSequenceSettings(still: StillExportSettings(format: .png, resolution: .custom(width: 320, height: 0)),
                                             interval: 3, contactSheetColumns: 2)
        let urls = try await model.exportFrames(settings)
        XCTAssertEqual(urls.count, 4)   // 0, 3 and 6 s, and the sheet
        XCTAssertEqual(try pixelSize(urls[0]).width, 320)
        let sheet = try pixelSize(urls[3])
        XCTAssertGreaterThan(sheet.width, 640)
        XCTAssertGreaterThan(sheet.height, 360)
    }

    func testTwoEditorsCanShareSameNamedExportsIndependently() async throws {
        let first = try await makeModel()
        let second = EditorModel(project: first.project, store: first.store)
        defer { first.close(); second.close() }
        await second.open()
        let settings = AnimatedExportSettings(format: .gif, width: 160, fps: 10, loopCount: 0, colorQuality: .low,
                                              range: .range(TimeRange(start: .zero, end: Time(seconds: 1))))
        let movie = first.exportAnimated(settings: settings)
        let original = try await movie.finished()
        let bytes = try Data(contentsOf: original)
        let other = try await second.exportAnimated(settings: settings).finished()
        XCTAssertEqual(original.lastPathComponent, other.lastPathComponent)
        XCTAssertNotEqual(original, other)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(movie.shareURL)), bytes)
        let still = try await first.exportStill(at: .zero)
        let otherStill = try await second.exportStill(at: .zero)
        XCTAssertNotEqual(still, otherStill)
        XCTAssertEqual(try pixelSize(still).width, 1280)
    }

    func testLastExportRejectsReplacementAndIgnoresMissingOrEmptyFiles() async throws {
        let job = ExportJob(kind: .animated)
        let url = try job.temporaryURL(for: "First cut", fileExtension: "gif")
        let preparing = await DirectExportFile.available(for: job)
        XCTAssertNil(preparing)
        job.start(work: {
            ExportJob.PreparedWork(url: url, estimatedBytes: 3) { _ in
                try Data([1, 2, 3]).write(to: url)
            }
        })
        _ = try await job.finished()
        let original = await DirectExportFile.available(for: job)
        XCTAssertEqual(original?.url, url)
        let same = await DirectExportFile.available(for: job)
        XCTAssertEqual(original, same)

        try Data([4, 5, 6]).write(to: url, options: .atomic)
        let replaced = await DirectExportFile.available(for: job)
        XCTAssertNil(replaced)
        // Reopening settings cannot establish a fresh baseline for a new file.
        let reopened = await DirectExportFile.available(for: job)
        XCTAssertNil(reopened)
        try Data().write(to: url)
        let empty = await DirectExportFile.available(for: job)
        XCTAssertNil(empty)
        try FileManager.default.removeItem(at: url)
        let gone = await DirectExportFile.available(for: job)
        XCTAssertNil(gone)
    }

    func testUnverifiedDirectExportNeverFinishes() async throws {
        for missing in [false, true] {
            let job = ExportJob(kind: .animated)
            let url = try job.temporaryURL(for: "First cut", fileExtension: "gif")
            job.start(work: {
                ExportJob.PreparedWork(url: url, estimatedBytes: 3) { _ in
                    if !missing { try Data().write(to: url) }
                }
            })
            do {
                _ = try await job.finished()
                XCTFail("No completed file exists")
            } catch {
                guard case .failed = job.state else { return XCTFail("Expected a failed export") }
            }
            XCTAssertNil(job.shareURL)
        }
    }

    func testAnimatedGIF() async throws {
        let model = try await makeModel()
        defer { model.close() }
        let settings = AnimatedExportSettings(format: .gif, width: 160, fps: 10, loopCount: 0, colorQuality: .low,
                                              range: .range(TimeRange(start: .zero, end: Time(seconds: 1))))
        let job = model.exportAnimated(settings: settings)
        let url = try await job.finished()
        let file = try pixelSize(url)
        XCTAssertEqual([file.width, file.height, file.frames], [160, 90, 10])
        XCTAssertEqual(url.pathExtension, "gif")
    }

    func testTextSamplesFitContainerAndKeepAdjacentFrameBoundaries() throws {
        for length in [7, 60 * 60 * 12] {
            let frame = FrameRate.ntsc24.frame
            let span = TimeRange(start: frame, duration: Time(seconds: Double(length)))
            let gap = TimedText.Sample(text: "", range: span)
            let cue = TimedText.Sample(text: "Next", range: TimeRange(start: span.end, duration: frame))
            let scale = ExportTextTracks.timeScale(for: [gap, cue])
            let blank = ExportTextTracks.timing(for: gap, scale: scale)
            let next = ExportTextTracks.timing(for: cue, scale: scale)
            XCTAssertLessThanOrEqual(blank.duration.value, Int64(UInt32.max))
            XCTAssertEqual(Time(blank.duration), span.duration)
            XCTAssertEqual(blank.presentationTimeStamp + blank.duration, next.presentationTimeStamp)
            if length == 7 { XCTAssertEqual(Time(next.duration), frame) }
        }
    }

    func testTextTracksInTheVideo() async throws {
        let model = try await makeModel()
        defer { model.close() }
        XCTAssertTrue(model.edit("Captions") {
            try $0.addCaptions([(text: "Hello", range: TimeRange(start: Time(seconds: 1), end: Time(seconds: 2)))])
        })
        XCTAssertTrue(model.edit("Markers") {
            _ = $0.addMarker(at: Time(seconds: 4), name: "Two")
        })
        let settings = ExportSettings(resolution: .hd720, audio: .none, includeCaptions: false,
                                      embedSubtitles: model.canEmbedSubtitles(.mp4),
                                      embedChapters: model.canEmbedChapters(.mp4))
        let url = try await model.export(settings: settings).finished()
        let asset = AVURLAsset(url: url)
        let subtitles = try await asset.loadTracks(withMediaType: .subtitle)
        let texts = try await asset.loadTracks(withMediaType: .text)
        XCTAssertEqual(subtitles.count, settings.embedSubtitles ? 1 : 0)
        XCTAssertEqual(texts.count, settings.embedChapters ? 1 : 0)
        let video = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(video.count, 1)
        let picture = try XCTUnwrap(video.first)
        let linked = try await picture.loadAssociatedTracks(ofType: .chapterList)
        XCTAssertEqual(linked.count, settings.embedChapters ? 1 : 0)
    }

    func testChapterInputCannotBeAddedWithoutAPlaybackAssociation() throws {
        guard let format = ExportTextTracks.formatDescription(.chapters, width: 1280, height: 720) else {
            throw XCTSkip("The device has no chapter text format")
        }
        let file = root.appendingPathComponent("unlinked.mov")
        let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
        let text = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: format)
        XCTAssertThrowsError(try ExportTextTracks.install(text, role: .chapters, writer: writer, video: nil)) { error in
            XCTAssertTrue(ExportError.message(for: error).contains("Embed marker chapters"))
        }
        XCTAssertEqual(writer.status, .unknown)
    }

    func testMissingSubtitleSelectionFailsBeforePublishingAnyFile() async throws {
        let model = try await makeModel()
        defer { model.close() }
        let file = root.appendingPathComponent("missing-track.mp4")
        let settings = ExportSettings(audio: .none, embedSubtitles: true, subtitleTrackID: UUID())
        let job = model.export(settings: settings, to: file)
        do {
            _ = try await job.finished()
            XCTFail("A missing subtitle selection must not be silently omitted")
        } catch {
            guard case .failed(let message) = job.state else { return XCTFail("Expected a failed job") }
            XCTAssertTrue(message.contains("Embed switchable subtitles"))
            XCTAssertNil(job.shareURL)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testSubtitleFile() async throws {
        let model = try await makeModel()
        defer { model.close() }
        XCTAssertThrowsError(try model.exportSubtitles(format: .srt))
        XCTAssertTrue(model.edit("Captions") {
            try $0.addCaptions([(text: "Hello", range: TimeRange(start: Time(seconds: 1), end: Time(seconds: 2)))])
        })
        let url = try model.exportSubtitles(format: .webVTT)
        XCTAssertEqual(url.pathExtension, "vtt")
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix("WEBVTT\n"))
    }
}
