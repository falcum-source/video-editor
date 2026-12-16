import AVFoundation
import EditorCore
import XCTest
@testable import Editor

/// The render cache: rendered units put into the player's timeline (sizes and timing), the renderer and the files.
final class RenderCacheEngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())
    private let settings = RenderCacheSettings(width: 640, height: 360, salt: "test")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("render-cache-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// The demo project (red 0–3 s, green 3–6 s, blue 6–9 s; a yellow picture over 2–5 s), opened.
    private func demo() async throws -> (Project, MediaLibrary, MediaLibrary.Loaded?, RenderCacheStore) {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        await library.open(project.media)
        let filler = await SampleMedia.filler()
        return (project, library, filler, RenderCacheStore(projectID: project.id, root: root.appendingPathComponent("Render")))
    }

    /// A stand-in render file for a unit: a plain video of the cache's size and the given length.
    private func file(for unit: RenderUnit, seconds: Double, in cache: RenderCacheStore) async throws -> RenderedFile {
        try FileManager.default.createDirectory(at: cache.folder, withIntermediateDirectories: true)
        try await SampleMedia.makeVideo(at: cache.url(for: unit.hash), width: settings.width, height: settings.height,
                                        seconds: seconds, fps: 30, color: SampleMedia.demoGreen)
        let openedFound = await cache.open(unit.hash)
        return try XCTUnwrap(openedFound)
    }

    private func rendered(_ files: [String: RenderedFile], settings: RenderCacheSettings? = nil,
                          pinned: [RenderPlacement]? = nil,
                          placed: (([RenderPlacement]) -> Void)? = nil) -> RenderedUnits {
        let settings = settings ?? self.settings
        var units = RenderedUnits(settings: settings, files: files,
                                  plan: { RenderCachePlan.units($0, settings: settings, hashing: $1) })
        units.pinned = pinned
        units.placed = placed
        return units
    }

    private func assertNoHoles(_ built: BuiltTimeline, file: StaticString = #filePath, line: UInt = #line) {
        var cursor = Time.zero
        for instruction in built.videoComposition.instructions {
            XCTAssertEqual(Time(instruction.timeRange.start), cursor, "a hole or an overlap", file: file, line: line)
            cursor = Time(instruction.timeRange.end)
        }
        XCTAssertEqual(cursor, built.duration, file: file, line: line)
    }

    // MARK: Substitution

    func testRenderedUnitPlaysAsOnePlainLayer() async throws {
        let (project, library, filler, cache) = try await demo()
        let units = RenderCachePlan.units(project, settings: settings)
        let unit = try XCTUnwrap(units.first)
        XCTAssertEqual(unit.range, TimeRange(start: .zero, end: Time(seconds: 2)))
        let made = try await file(for: unit, seconds: 2, in: cache)

        let plain = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler,
                                                           media: .originals(library)))
        var placed: [RenderPlacement]?
        let resolver = MediaResolver.originals(library).rendering(rendered([unit.hash: made]) { placed = $0 })
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler, media: resolver))

        XCTAssertEqual(placed, [RenderPlacement(range: unit.range, hash: unit.hash)])
        XCTAssertEqual(built.duration, plain.duration)
        // Drawn at the project's size as before: the preview scales its copy; export builds without it.
        XCTAssertEqual(built.videoComposition.renderSize, plain.videoComposition.renderSize)
        XCTAssertEqual(built.composition.tracks(withMediaType: .video).count,
                       plain.composition.tracks(withMediaType: .video).count + 1)
        // The sound is the same.
        XCTAssertEqual(built.composition.tracks(withMediaType: .audio).count, plain.composition.tracks(withMediaType: .audio).count)
        XCTAssertEqual(built.audioMix.inputParameters.count, plain.audioMix.inputParameters.count)

        // The file on its own track, exactly over the unit.
        let plainIDs = Set(plain.composition.tracks(withMediaType: .video).map(\.trackID))
        let lane = try XCTUnwrap(built.composition.tracks(withMediaType: .video).first { !plainIDs.contains($0.trackID) })
        let pieces = lane.segments.filter { !$0.isEmpty }
        XCTAssertEqual(pieces.count, 1)
        XCTAssertEqual(Time(pieces[0].timeMapping.target.start), unit.range.start)
        XCTAssertEqual(Time(pieces[0].timeMapping.target.duration).seconds, unit.range.duration.seconds, accuracy: 1e-6)

        // Its stretch is drawn from that track alone, as a plain picture stretched to the frame.
        assertNoHoles(built)
        XCTAssertEqual(built.videoComposition.instructions.count, plain.videoComposition.instructions.count)
        let instruction = try XCTUnwrap(built.videoComposition.instructions.first as? FrameInstruction)
        XCTAssertEqual(Time(instruction.timeRange.start), unit.range.start)
        XCTAssertEqual(Time(instruction.timeRange.duration), unit.range.duration)
        XCTAssertEqual(instruction.layers.count, 1)
        XCTAssertEqual(instruction.requiredSourceTrackIDs?.compactMap { ($0 as? NSNumber)?.int32Value }, [lane.trackID])
        guard case .track(let id, let orientation) = instruction.layers[0].source else { return XCTFail("not a track") }
        XCTAssertEqual(id, lane.trackID)
        XCTAssertEqual(orientation, .up)
        XCTAssertEqual(instruction.layers[0].clip.transform.fit, .stretch)
        XCTAssertNotNil(Compositor.plainLayer(instruction, at: Time(seconds: 1)))
        // Stretched from the cache's size to the frame, nothing else.
        let size = built.videoComposition.renderSize
        let m = Compositor.placement(CGRect(x: 0, y: 0, width: settings.width, height: settings.height), in: size,
                                     instruction.layers[0].clip.transform(at: Time(seconds: 1)))
        XCTAssertEqual(m.a, size.width / CGFloat(settings.width), accuracy: 1e-9)
        XCTAssertEqual(m.d, size.height / CGFloat(settings.height), accuracy: 1e-9)
        XCTAssertEqual(m.tx, 0, accuracy: 1e-6)
        XCTAssertEqual(m.ty, 0, accuracy: 1e-6)
        // The rest is drawn as before.
        for (a, b) in zip(built.videoComposition.instructions.dropFirst(), plain.videoComposition.instructions.dropFirst()) {
            XCTAssertEqual(a.timeRange, b.timeRange)
            XCTAssertEqual((a as? FrameInstruction)?.layers.count, (b as? FrameInstruction)?.layers.count)
        }

        // Export (no resolver) never plays render files.
        let export = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))
        XCTAssertEqual(export.composition.tracks(withMediaType: .video).count, plain.composition.tracks(withMediaType: .video).count)
    }

    func testAUnitInsideALongerStretchSplitsIt() async throws {
        let (project, library, filler, cache) = try await demo()
        let short = RenderCacheSettings(width: 640, height: 360, maxUnitDuration: Time(seconds: 1), salt: "test")
        let units = RenderCachePlan.units(project, settings: short)
        let second = try XCTUnwrap(units.first { $0.range.start == Time(seconds: 1) })
        XCTAssertEqual(second.range.duration, Time(seconds: 1))
        let made = try await file(for: second, seconds: 1, in: cache)

        let resolver = MediaResolver.originals(library).rendering(rendered([second.hash: made], settings: short))
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler, media: resolver))
        assertNoHoles(built)
        let instructions = built.videoComposition.instructions.compactMap { $0 as? FrameInstruction }
        // 0–1 drawn live (the red clip), 1–2 from the file, then as before from 2 s.
        XCTAssertEqual(instructions.prefix(3).map { Time($0.timeRange.start) }, [.zero, Time(seconds: 1), Time(seconds: 2)])
        XCTAssertEqual(instructions[0].layers.first?.clip.mediaID, project.videoTracks[0].clips[0].mediaID)
        XCTAssertEqual(instructions[1].layers.count, 1)
        XCTAssertEqual(instructions[1].layers.first?.clip.mediaID, RenderSubstitution.mediaID)
        XCTAssertEqual(Time(instructions[1].timeRange.duration), Time(seconds: 1))
    }

    func testAFileOfTheWrongLengthOrAnEditedUnitIsNotPlayed() async throws {
        let (project, library, filler, cache) = try await demo()
        let unit = try XCTUnwrap(RenderCachePlan.units(project, settings: settings).first)
        let plain = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler, media: .originals(library)))

        // Half the unit's length: not this unit's file.
        let short = try await file(for: unit, seconds: 1, in: cache)
        var placed: [RenderPlacement]?
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler,
                                                           media: MediaResolver.originals(library).rendering(rendered([unit.hash: short]) { placed = $0 })))
        XCTAssertEqual(placed, [])
        XCTAssertEqual(built.composition.tracks(withMediaType: .video).count, plain.composition.tracks(withMediaType: .video).count)
        XCTAssertEqual(built.videoComposition.instructions.count, plain.videoComposition.instructions.count)

        // The right file, but the clip was changed since: the unit has another hash now.
        let made = try await file(for: unit, seconds: 2, in: cache)
        var edited = project
        let red = project.videoTracks[0].clips[0].id
        try edited.adjust(red) { $0.color.exposure = 1 }
        let other = try XCTUnwrap(CompositionBuilder.build(edited, library: library, filler: filler,
                                                           media: MediaResolver.originals(library).rendering(rendered([unit.hash: made]))))
        XCTAssertFalse(other.videoComposition.instructions.contains {
            ($0 as? FrameInstruction)?.layers.first?.clip.mediaID == RenderSubstitution.mediaID
        })

        // Pinned during a drag: the file keeps its place on the timeline (the player can swap the drawing in), but
        // the edited unit is drawn live.
        let pin = [RenderPlacement(range: unit.range, hash: unit.hash)]
        let dragged = try XCTUnwrap(CompositionBuilder.build(edited, library: library, filler: filler,
                                                             media: MediaResolver.originals(library).rendering(rendered([unit.hash: made], pinned: pin))))
        XCTAssertEqual(dragged.composition.tracks(withMediaType: .video).count, plain.composition.tracks(withMediaType: .video).count + 1)
        XCTAssertFalse(dragged.videoComposition.instructions.contains {
            ($0 as? FrameInstruction)?.layers.first?.clip.mediaID == RenderSubstitution.mediaID
        })
        // And unedited, the pinned file is drawn.
        let still = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler,
                                                           media: MediaResolver.originals(library).rendering(rendered([unit.hash: made], pinned: pin))))
        XCTAssertEqual((still.videoComposition.instructions.first as? FrameInstruction)?.layers.first?.clip.mediaID,
                       RenderSubstitution.mediaID)
    }

    @MainActor
    func testDisablingClipsDropsLivePictureAudioAndPinnedRenderUntilUndo() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let red = try XCTUnwrap(project.videoTracks.first?.clips.first)
        let tone = try XCTUnwrap(project.audioTracks.first?.clips.first)
        let unit = try XCTUnwrap(RenderCachePlan.units(project, settings: settings).first)
        let cache = RenderCacheStore(projectID: project.id, root: root.appendingPathComponent("Render"))
        let made = try await file(for: unit, seconds: unit.range.duration.seconds, in: cache)
        let pin = [RenderPlacement(range: unit.range, hash: unit.hash)]
        let model = EditorModel(project: project, store: store)
        await model.open()
        defer {
            model.close()
            model.versionKeeper.flush()
            store.thumbnailer.cancel(project.id)
        }
        func firstLayers(_ item: AVPlayerItem?) throws -> [FrameLayer] {
            try XCTUnwrap(item?.videoComposition?.instructions.first as? FrameInstruction).layers
        }
        func renderedLayers(pinned: Bool) throws -> [FrameLayer] {
            let units = rendered([unit.hash: made], pinned: pinned ? pin : nil)
            let resolver = MediaResolver.originals(model.library).rendering(units)
            let built = try XCTUnwrap(CompositionBuilder.build(model.project, library: model.library,
                                                               filler: model.filler, media: resolver))
            return try XCTUnwrap(built.videoComposition.instructions.first as? FrameInstruction).layers
        }

        let player = model.player.player
        XCTAssertEqual(try firstLayers(player.currentItem).first?.clip.id, red.id)
        XCTAssertEqual(try renderedLayers(pinned: true).first?.clip.mediaID, RenderSubstitution.mediaID)
        model.selection = red.id
        XCTAssertTrue(model.setClipEnabled(red.id, to: false))
        XCTAssertTrue(try firstLayers(player.currentItem).isEmpty)
        XCTAssertTrue(try renderedLayers(pinned: true).isEmpty)
        XCTAssertTrue(try renderedLayers(pinned: false).isEmpty)
        XCTAssertFalse(try XCTUnwrap(player.currentItem?.asset.tracks(withMediaType: .audio)).isEmpty)
        model.selection = tone.id
        XCTAssertTrue(model.setClipEnabled(tone.id, to: false))
        XCTAssertTrue(try XCTUnwrap(player.currentItem?.asset.tracks(withMediaType: .audio)).isEmpty)
        XCTAssertEqual(model.player.duration, project.duration)
        model.undo()
        XCTAssertFalse(try XCTUnwrap(player.currentItem?.asset.tracks(withMediaType: .audio)).isEmpty)
        model.undo()
        XCTAssertEqual(try firstLayers(player.currentItem).first?.clip.id, red.id)
        XCTAssertEqual(try renderedLayers(pinned: false).first?.clip.mediaID, RenderSubstitution.mediaID)
    }

    @MainActor
    func testUnopenedProjectDropsCachedCoverAfterDisablingLastPicture() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        var project = try store.create(name: "Cover")
        let source = root.appendingPathComponent("Cover.png")
        try SampleMedia.makeImage(at: source, width: 64, height: 64, color: SampleMedia.demoYellow)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: source)
        project.media.append(item)
        let clip = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        try store.save(project)
        let model = EditorModel(project: project, store: store)
        let url = store.thumbnailURL(project.id)
        await store.thumbnailer.make(model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        model.selection = clip.id
        XCTAssertTrue(model.setClipEnabled(clip.id, to: false))
        model.close()
        model.versionKeeper.flush()
        await store.thumbnailer.flush(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(store.summaries.first?.thumbnailURL)
    }

    func testCacheRejectsRoughReverseFramesAndStaleRelinkedMedia() async throws {
        let (project, library, _, _) = try await demo()
        let unit = try XCTUnwrap(RenderCachePlan.units(project, settings: settings).first)
        let clip = try XCTUnwrap(project.videoTracks.first?.clips.first)
        XCTAssertTrue(RenderCacheController.sourcesReady(project, range: unit.range, library: library))
        var reversed = project
        _ = try reversed.setReversed(clip.id, true)
        XCTAssertFalse(RenderCacheController.sourcesReady(reversed, range: unit.range, library: library))

        var relinked = project
        let index = try XCTUnwrap(project.media.firstIndex { $0.id == clip.mediaID })
        let replacement = try XCTUnwrap(project.media.first { $0.kind == .video && $0.id != clip.mediaID })
        relinked.media[index].fileName = replacement.fileName
        XCTAssertFalse(RenderCacheController.sourcesReady(relinked, range: unit.range, library: library))
    }

    func testReopeningSamePathVideoRejectsThePreviousRender() async throws {
        let (project, library, _, _) = try await demo()
        let before = library.pictureRevisions
        let unit = try XCTUnwrap(before.units(project, settings: settings).first)
        let clip = try XCTUnwrap(project.videoTracks.first?.clips.first)
        let item = try XCTUnwrap(project.mediaItem(clip.mediaID))
        let file = library.url(item)
        try Data(contentsOf: file).write(to: file, options: .atomic)
        XCTAssertFalse(RenderCacheController.sourcesReady(project, range: unit.range, library: library))
        let reopened = await library.prepare(item)
        library.install(reopened, for: item.id)
        XCTAssertTrue(RenderCacheController.sourcesReady(project, range: unit.range, library: library))
        let after = library.pictureRevisions
        XCTAssertFalse(before === after)
        XCTAssertNotEqual(unit.hash, after.units(project, settings: settings).first?.hash)
        library.install(reopened, for: item.id)
        XCTAssertTrue(after === library.pictureRevisions)
    }

    // MARK: Rendering

    func testRenderingAUnitWritesItsFileAtTheCacheSize() async throws {
        let (project, library, filler, cache) = try await demo()
        // 2–3 s: the red clip with the yellow picture over it.
        let unit = try XCTUnwrap(RenderCachePlan.units(project, settings: settings).first { $0.range.start == Time(seconds: 2) })
        XCTAssertEqual(unit.range.duration, Time(seconds: 1))
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))
        let job = try RenderUnitJob(unit: unit, built: built, settings: settings, frameRate: project.settings.frameRate, store: cache)
        try await job.run()

        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.url(for: unit.hash).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.partialURL(for: unit.hash).path))
        XCTAssertEqual(cache.hashesOnDisk(), [unit.hash])
        let asset = AVURLAsset(url: cache.url(for: unit.hash), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let trackFound = try await asset.loadTracks(withMediaType: .video).first
        let track = try XCTUnwrap(trackFound)
        let sound = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(sound.isEmpty)
        let (size, range) = try await track.load(.naturalSize, .timeRange)
        XCTAssertEqual(size, CGSize(width: settings.width, height: settings.height))
        XCTAssertEqual(range.start.seconds, 0, accuracy: 1.0 / 60)
        XCTAssertEqual(range.duration.seconds, 1, accuracy: 1.0 / 30 + 0.001)
        // One frame per project frame, on the frame grid from the file's start.
        let times = try XCTUnwrap(MediaOptimizer.frameTimes(asset: asset, track: track, limit: nil))
        XCTAssertEqual(times.count, 30)
        for (index, time) in times.enumerated() {
            XCTAssertEqual(time.seconds, Double(index) / 30, accuracy: 0.001)
        }

        // And it plays in its unit's place.
        let madeFound = await cache.open(unit.hash)
        let made = try XCTUnwrap(madeFound)
        var placed: [RenderPlacement]?
        let preview = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler,
                                                             media: MediaResolver.originals(library).rendering(rendered([unit.hash: made]) { placed = $0 })))
        XCTAssertEqual(placed, [RenderPlacement(range: unit.range, hash: unit.hash)])
        let drawn = try XCTUnwrap(preview.videoComposition.instructions.compactMap { $0 as? FrameInstruction }
            .first { Time($0.timeRange.start) == unit.range.start })
        XCTAssertEqual(drawn.layers.count, 1)
        XCTAssertEqual(drawn.layers.first?.clip.mediaID, RenderSubstitution.mediaID)
    }

    func testCancelledRenderLeavesNothing() async throws {
        let (project, library, filler, cache) = try await demo()
        let unit = try XCTUnwrap(RenderCachePlan.units(project, settings: settings).last)
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))
        let job = try RenderUnitJob(unit: unit, built: built, settings: settings, frameRate: project.settings.frameRate, store: cache)
        job.cancel()
        do {
            try await job.run()
            XCTFail("a cancelled render finished")
        } catch {}
        XCTAssertEqual(cache.hashesOnDisk(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.partialURL(for: unit.hash).path))
    }

    // MARK: Files

    func testEvictionSkipsOtherProjectsActiveWriters() throws {
        let a = RenderCacheStore(projectID: UUID(), root: root)
        let b = RenderCacheStore(projectID: UUID(), root: root)
        try FileManager.default.createDirectory(at: b.folder, withIntermediateDirectories: true)
        let work = b.partialURL(for: "work-" + UUID().uuidString)
        try Data(count: 4096).write(to: work)
        a.evict(limit: 0, keep: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.path))
    }

    func testStoreKeepsFinishedFilesAndEvictsTheOldest() throws {
        let cacheRoot = root.appendingPathComponent("Render")
        let a = RenderCacheStore(projectID: UUID(), root: cacheRoot), b = RenderCacheStore(projectID: UUID(), root: cacheRoot)
        let one = String(repeating: "1", count: 64), two = String(repeating: "2", count: 64), three = String(repeating: "3", count: 64)
        for store in [a, b] { try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true) }
        try Data(count: 1000).write(to: a.url(for: one))
        try Data(count: 1000).write(to: a.url(for: two))
        try Data(count: 1000).write(to: b.url(for: three))
        try Data(count: 1000).write(to: a.partialURL(for: three))
        let old = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes([.modificationDate: old.addingTimeInterval(-60)], ofItemAtPath: b.url(for: three).path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: a.url(for: one).path)

        XCTAssertEqual(a.hashesOnDisk(), [one, two])
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.partialURL(for: three).path))
        XCTAssertEqual(a.bytes, 2000)
        XCTAssertEqual(a.totalBytes, 3000)

        // Over 2000 bytes: the oldest (the other project's) goes first, then this one's oldest unless kept.
        XCTAssertEqual(a.evict(limit: 2500, keep: []), [])
        XCTAssertEqual(b.hashesOnDisk(), [])
        XCTAssertEqual(a.evict(limit: 1000, keep: [one]), [two])
        XCTAssertEqual(a.hashesOnDisk(), [one])
        a.markUsed([one])
        a.deleteAll()
        XCTAssertEqual(a.hashesOnDisk(), [])
        XCTAssertEqual(a.totalBytes, 0)
    }

    @MainActor
    func testQualitySwitchDefersPlanningAndReplacesCachedPictureAfterPlayback() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = EditorModel(project: project, store: store)
        defer {
            model.close()
            model.versionKeeper.flush()
            store.thumbnailer.cancel(project.id)
        }
        // Stage a half-size render before the player's cache scans its private folder.
        model.player.previewQuality = .half
        let cacheRoot = root.appendingPathComponent("Render")
        let disk = RenderCacheStore(projectID: project.id, root: cacheRoot)
        let settings = model.renderCache.settings(for: project)
        await model.library.open(project.media)
        let unit = try XCTUnwrap(model.library.pictureRevisions.units(project, settings: settings).first)
        _ = try await file(for: unit, seconds: unit.range.duration.seconds, in: disk)
        let cache = RenderCacheController(model: model, root: cacheRoot)
        model.renderCache = cache
        await model.open()

        @MainActor func firstSource() -> UUID? {
            let instructions = model.player.player.currentItem?.videoComposition?.instructions
            return (instructions?.first as? FrameInstruction)?.layers.first?.clip.mediaID
        }
        @MainActor func waitForSource(_ expected: UUID) async throws {
            for _ in 0..<100 {
                cache.tick()
                if firstSource() == expected { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(firstSource(), expected)
        }
        try await waitForSource(RenderSubstitution.mediaID)
        XCTAssertEqual(cache.bar.first?.status, .rendered)
        let item = try XCTUnwrap(model.player.player.currentItem)
        // Reversing a quality change before the adoption delay must keep the warm item.
        model.player.previewQuality = .full
        cache.tick()
        model.player.previewQuality = .half
        cache.tick()
        try await Task.sleep(for: .seconds(1))
        cache.tick()
        XCTAssertTrue(model.player.player.currentItem === item)
        model.player.play()
        XCTAssertTrue(model.player.isPlaying)
        model.player.previewQuality = .full
        cache.tick()
        XCTAssertTrue(model.player.player.currentItem === item)
        XCTAssertEqual(cache.bar.first?.status, .rendered, "Only plan the new resolution after playback stops")
        model.player.pause()
        cache.tick()
        // Pause only enqueues a cold plan. Replay can start before the main queue
        // accepts it, and its completion cannot change the running player's item.
        XCTAssertEqual(cache.bar.first?.status, .rendered)
        model.player.play()
        try await Task.sleep(for: .milliseconds(250))
        cache.tick()
        XCTAssertTrue(model.player.player.currentItem === item)
        XCTAssertEqual(cache.bar.first?.status, .rendered)
        model.player.pause()
        let original = try XCTUnwrap(project.videoTracks.first?.clips.first?.mediaID)
        try await waitForSource(original)
        XCTAssertNotEqual(cache.bar.first?.status, .rendered)
        // The half-size file is already open, so no new disk callback announces it.
        model.player.previewQuality = .half
        try await waitForSource(RenderSubstitution.mediaID)
        XCTAssertEqual(cache.bar.first?.status, .rendered)
    }

    func testMemoryWarningsDiscardThePlanWithoutQueuingMoreSnapshots() {
        var planning = RenderCacheController.PassivePlanning.idle
        planning.invalidate()
        XCTAssertTrue(planning.begin())
        for _ in 0..<10 {
            planning.invalidate()
            XCTAssertFalse(planning.begin(), "An invalidated worker still owns the slot")
        }
        XCTAssertFalse(planning.finish(), "Never publish the pre-warning result")
        XCTAssertTrue(planning.begin())
        XCTAssertFalse(planning.begin())
        XCTAssertTrue(planning.finish())
    }

    @MainActor
    func testRenderBarFollowsTheModel() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let red = project.videoTracks[0].clips[0].id
        let model = EditorModel(project: project, store: store)
        await model.open()
        defer {
            model.close()
            model.versionKeeper.flush()
            store.thumbnailer.cancel(project.id)
        }
        let cache = RenderCacheController(model: model, root: root.appendingPathComponent("Render"))
        cache.tick()
        XCTAssertTrue(cache.bar.isEmpty, "A cold plan must leave the main thread before publishing")
        // The first worker saw a light clip. Its result must not be published after this edit.
        XCTAssertTrue(model.edit("Remove background") { _ = try $0.addEffect(.removeBackground, to: red) })
        for _ in 0..<100 {
            if !cache.bar.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        // The red clip (0–3 s) is heavy; the rest plays live.
        XCTAssertEqual(cache.bar.first?.status, .unrendered)
        XCTAssertEqual(cache.bar.first?.range, TimeRange(start: .zero, end: Time(seconds: 3)))
        XCTAssertEqual(cache.bar.last?.status, RenderStatus.none)
        XCTAssertEqual(cache.bar.last?.range.end, Time(seconds: 9))
    }
}
