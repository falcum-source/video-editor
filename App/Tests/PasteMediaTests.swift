import AVFoundation
import EditorCore
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Editor

/// Pasting and dropping media from other apps (EditorModel+Paste.swift, MediaTransfer.swift), with a named
/// pasteboard of the test's own so the device's clipboard is left alone and no paste prompt shows.
final class PasteMediaTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())
    private var pasteboard: UIPasteboard!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("paste-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        pasteboard = try XCTUnwrap(UIPasteboard(name: UIPasteboard.Name("paste-tests-" + UUID().uuidString), create: true))
    }

    override func tearDownWithError() throws {
        if let pasteboard { UIPasteboard.remove(withName: pasteboard.name) }
        try? FileManager.default.removeItem(at: root)
    }

    private func openDemo() async throws -> EditorModel {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        return model
    }

    // MARK: Made-up media

    /// A square picture of one colour; with `hole`, its top-left quarter fully transparent.
    private func picture(_ side: Int, red: CGFloat, hole: Bool = false) throws -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: red, green: 0.2, blue: 0.3, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        // CGContext's origin is the bottom left: the top-left quarter is the upper half's left.
        if hole { context.clear(CGRect(x: 0, y: side / 2, width: side / 2, height: side / 2)) }
        return try XCTUnwrap(context.makeImage())
    }

    private func encode(_ images: [CGImage], as type: UTType, frameProperties: [CFString: Any]? = nil,
                        fileProperties: [CFString: Any]? = nil) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, images.count, nil))
        if let fileProperties { CGImageDestinationSetProperties(destination, fileProperties as CFDictionary) }
        for image in images { CGImageDestinationAddImage(destination, image, frameProperties as CFDictionary?) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func gif(frames: Int) throws -> Data {
        let images = try (0..<frames).map { try picture(32, red: CGFloat($0) / CGFloat(max(frames - 1, 1))) }
        return try encode(images, as: .gif,
                          frameProperties: [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]],
                          fileProperties: [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]])
    }

    /// A QuickTime movie with picture and sound, two seconds long.
    private func movieWithSound() async throws -> Data {
        let video = root.appendingPathComponent("picture.mov"), tone = root.appendingPathComponent("tone.m4a")
        let out = root.appendingPathComponent("movie.mov")
        try await SampleMedia.makeVideo(at: video, width: 160, height: 90, seconds: 2, color: SampleMedia.demoRed)
        try SampleMedia.makeTone(at: tone, seconds: 2)
        let composition = AVMutableComposition()
        let pictureAsset = AVURLAsset(url: video), soundAsset = AVURLAsset(url: tone)
        let pictureTracks = try await pictureAsset.loadTracks(withMediaType: .video)
        let soundTracks = try await soundAsset.loadTracks(withMediaType: .audio)
        let pictureTrack = try XCTUnwrap(pictureTracks.first), soundTrack = try XCTUnwrap(soundTracks.first)
        let pictureLength = try await pictureAsset.load(.duration), soundLength = try await soundAsset.load(.duration)
        let length = min(pictureLength, soundLength)
        let range = CMTimeRange(start: .zero, duration: length)
        try XCTUnwrap(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
            .insertTimeRange(range, of: pictureTrack, at: .zero)
        try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
            .insertTimeRange(range, of: soundTrack, at: .zero)
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = out
        session.outputFileType = .mov
        await session.export()
        XCTAssertEqual(session.status, .completed, String(describing: session.error))
        return try Data(contentsOf: out)
    }

    // MARK: Tests

    func testAGIFKeepsItsAnimationAndIsPreferredToItsStill() async throws {
        let model = try await openDemo()
        // Safari and Messages offer a GIF together with a still of its first frame.
        let still = try encode([picture(32, red: 1)], as: .png)
        pasteboard.setItems([[UTType.png.identifier: still, UTType.gif.identifier: try gif(frames: 3)]])
        XCTAssertTrue(model.canPasteMedia(from: pasteboard))

        let ids = await model.pasteMedia(from: pasteboard)
        await MainActor.run {
            defer { model.close(); model.versionKeeper.flush() }
            XCTAssertEqual(ids.count, 1)
            guard let item = ids.first.flatMap({ model.project.mediaItem($0) }) else { return XCTFail("not imported") }
            XCTAssertEqual(item.kind, .image)
            XCTAssertEqual(item.name, "Pasted GIF 1")
            XCTAssertEqual((item.fileName as NSString).pathExtension, "gif")
            XCTAssertEqual(item.animation?.frameDurations.count, 3, "the GIF's frames")
            XCTAssertEqual(item.width, 32)
            // On the timeline, as one undo step.
            XCTAssertTrue(model.project.tracks.contains { $0.clips.contains { $0.mediaID == item.id } })
            XCTAssertEqual(model.undoName, "Add media")
            XCTAssertNil(model.message)
        }

        // Pasted again: the next number.
        let again = await model.pasteMedia(from: pasteboard)
        await MainActor.run {
            XCTAssertEqual(again.first.flatMap { model.project.mediaItem($0) }?.name, "Pasted GIF 2")
        }
    }

    @MainActor
    func testPNGKeepsItsTransparency() async throws {
        let model = try await openDemo()
        defer { model.close(); model.versionKeeper.flush() }
        pasteboard.setItems([[UTType.png.identifier: try encode([picture(64, red: 1, hole: true)], as: .png)]])

        let ids = await model.pasteMedia(from: pasteboard)
        let item = try XCTUnwrap(ids.first.flatMap { model.project.mediaItem($0) }, model.message ?? "PNG was not imported")
        XCTAssertEqual(item.name, "Pasted picture 1")
        XCTAssertEqual((item.fileName as NSString).pathExtension, "png")
        try assertTransparentCorner(model.library.url(item))
    }

    @MainActor
    func testPNGProviderFailureUsesOnlyTheUnchangedSinglePaste() async throws {
        let png = try encode([picture(64, red: 1, hole: true)], as: .png)
        let type = UTType.png.identifier
        pasteboard.setItems([[type: png]])
        let fallback = MediaTransfer.PasteboardPNG(pasteboard)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { done in
            done(nil, NSError(domain: "NSItemProviderErrorDomain", code: -1000))
            return nil
        }
        let file = try await MediaTransfer.load(provider, pngFallback: fallback, name: { _ in "Recovered" })
        defer { file.remove() }
        XCTAssertEqual(file.url.pathExtension, "png")
        try assertTransparentCorner(file.url)

        pasteboard.setItems([[type: try encode([picture(64, red: 0.2)], as: .png)]])
        XCTAssertNil(fallback.read(), "A later copy must not replace the picture being pasted")
        pasteboard.setItems([[type: png], [type: png]])
        XCTAssertNil(MediaTransfer.PasteboardPNG(pasteboard).read(), "Never duplicate the first picture of a batch")
    }

    private func assertTransparentCorner(_ url: URL) throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyHasAlpha] as? Bool, true)
        // The transparent corner is still transparent, the rest opaque.
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: 64, height: 64, bitsPerComponent: 8,
                                          bytesPerRow: 64 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
            return true
        }
        XCTAssertTrue(drawn)
        // Rows from the top in memory: (8, 8) is in the hole, (48, 48) isn't.
        XCTAssertEqual(pixels[(8 * 64 + 8) * 4 + 3], 0)
        XCTAssertEqual(pixels[(48 * 64 + 48) * 4 + 3], 255)
    }

    func testAMovieComesInWithItsSound() async throws {
        let model = try await openDemo()
        pasteboard.setItems([[UTType.quickTimeMovie.identifier: try await movieWithSound()]])

        let ids = await model.pasteMedia(from: pasteboard)
        await MainActor.run {
            defer { model.close(); model.versionKeeper.flush() }
            guard let item = ids.first.flatMap({ model.project.mediaItem($0) }) else { return XCTFail("not imported") }
            XCTAssertEqual(item.kind, .video)
            XCTAssertTrue(item.hasAudio)
            XCTAssertEqual(item.name, "Pasted video 1")
            XCTAssertEqual(item.duration.seconds, 2, accuracy: 0.1)
            // Its picture on a video track and its sound on an audio track, linked.
            let picture = model.project.videoTracks.lazy.flatMap(\.clips).first { $0.mediaID == item.id }
            let sound = model.project.audioTracks.lazy.flatMap(\.clips).first { $0.mediaID == item.id }
            XCTAssertNotNil(picture)
            XCTAssertNotNil(sound)
            XCTAssertNotNil(picture?.linkID)
            XCTAssertEqual(picture?.linkID, sound?.linkID)
        }
    }

    func testADropGoesWhereItWasDropped() async throws {
        let model = try await openDemo()
        let png = try encode([picture(32, red: 0.5)], as: .png)
        let provider = NSItemProvider()
        provider.suggestedName = "Sticker"
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in
            done(png, nil)
            return nil
        }
        let track = await MainActor.run { () -> UUID in
            let before = Set(model.project.videoTracks.map(\.id))
            model.addTrack(.video)
            return model.project.videoTracks.first { !before.contains($0.id) }!.id
        }
        let ids = await model.importDropped([provider], at: Time(seconds: 5), track: track)
        await MainActor.run {
            defer { model.close(); model.versionKeeper.flush() }
            guard let item = ids.first.flatMap({ model.project.mediaItem($0) }) else { return XCTFail("not imported") }
            XCTAssertEqual(item.name, "Sticker", "the item's own name")
            let clips = model.project.track(track)?.clips ?? []
            XCTAssertEqual(clips.count, 1)
            XCTAssertEqual(clips.first?.mediaID, item.id)
            XCTAssertEqual(clips.first?.start, model.project.settings.frameRate.snap(Time(seconds: 5)))
        }
    }

    func testNothingOrSomethingElseOnTheClipboard() async throws {
        let model = try await openDemo()
        pasteboard.items = []
        XCTAssertFalse(model.canPasteMedia(from: pasteboard))
        let empty = await model.pasteMedia(from: pasteboard)
        await MainActor.run {
            XCTAssertTrue(empty.isEmpty)
            XCTAssertEqual(model.message, "Nothing to paste.")
            model.message = nil
        }

        pasteboard.string = "Just words"
        XCTAssertFalse(model.canPasteMedia(from: pasteboard))
        let steps = await MainActor.run { model.undoName }
        let ids = await model.pasteMedia(from: pasteboard)
        await MainActor.run {
            defer { model.close(); model.versionKeeper.flush() }
            XCTAssertTrue(ids.isEmpty)
            XCTAssertEqual(model.message, "Nothing to paste: what is copied isn't a picture, video or sound.")
            XCTAssertEqual(model.undoName, steps, "nothing changed")
        }
    }

    func testTypePreferenceAndNames() {
        XCTAssertEqual(MediaTransfer.kind(of: .gif), .gif)
        XCTAssertEqual(MediaTransfer.kind(of: .webP), .animated)
        XCTAssertEqual(MediaTransfer.kind(of: .png), .picture)
        XCTAssertEqual(MediaTransfer.kind(of: .quickTimeMovie), .video)
        XCTAssertEqual(MediaTransfer.kind(of: .mpeg4Audio), .sound)
        XCTAssertNil(MediaTransfer.kind(of: .plainText))
        XCTAssertEqual(MediaTransfer.fileExtension(for: .movie), "mov")
        XCTAssertEqual(MediaTransfer.fileExtension(for: .gif), "gif")
        XCTAssertEqual(EditorModel.freeName("Pasted GIF", used: ["Pasted GIF 1", "Pasted GIF 3"]), "Pasted GIF 2")
        XCTAssertTrue(EditorModel.pasteableTypeIdentifiers.contains("com.compuserve.gif"))
        XCTAssertNotNil(EditorAction.named("media.paste"))
        XCTAssertEqual(ActionSpec.find("media.paste")?.shortcut, KeyShortcut("v", .command))
    }
}
