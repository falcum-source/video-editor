import AVFoundation
import EditorCore
import XCTest
@testable import Editor

/// Proxies and media housekeeping on made-up media.
final class ProxyEngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxy-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testProxyModeIsSavedOnTheDevice() {
        let before = ProxyMode.saved
        defer { ProxyMode.saved = before }
        ProxyMode.saved = .always
        XCTAssertEqual(ProxyMode.saved, .always)
        ProxyMode.saved = .off
        XCTAssertEqual(ProxyMode.saved, .off)
    }

    @MainActor
    func testCanceledWriterAllowsReplacementWithSameMediaIDToQueue() async throws {
        let source = root.appendingPathComponent("source.mov")
        try await SampleMedia.makeVideo(at: source, width: 320, height: 180, seconds: 1, color: SampleMedia.demoRed)
        let library = MediaLibrary(folder: root.appendingPathComponent("media"))
        let first = try await library.importFile(at: source)
        var next = try await library.importFile(at: source)
        next.id = first.id
        await library.open([first])
        let replacement = await library.prepare(next)
        let manager = MediaManager(library: library, projectFolder: root, cacheFolder: root.appendingPathComponent("cache"))
        manager.projectOpened([first])
        // No suspension after starting A. The canceled writer still owns its
        // scratch path when B requests the same ID.
        manager.make([first.id])
        XCTAssertEqual(manager.status(first.id), .making(progress: 0))
        manager.deleteProxies()
        library.install(replacement, for: next.id)
        manager.projectOpened([next])
        manager.make([next.id])
        XCTAssertEqual(manager.status(next.id), .queued)
        XCTAssertEqual(manager.previewResolver(.always).entry(next.id)?.asset.url, library.url(next))
        manager.deleteProxies()
    }

    @MainActor
    func testLongRecordingProgressIsThrottledBeforeReachingMainActor() async {
        var samples: [Double] = []
        let report = MediaReadProgress.reporter { samples.append($0) }
        await Task.detached {
            let count = 60 * 60 * 120
            for frame in 1...count { report(Double(frame) / Double(count)) }
            report(1)
        }.value
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertLessThanOrEqual(samples.count, 100)
        XCTAssertGreaterThan(samples.count, 90)
        XCTAssertEqual(samples.last, 1)
        XCTAssertEqual(samples, samples.sorted())
    }

    func testCancelledOptimizerStopsAfterFirstFrameAndRemovesPartialMovie() async throws {
        let source = root.appendingPathComponent("video.mov")
        let output = root.appendingPathComponent("constant.mov")
        try await SampleMedia.makeVideo(at: source, width: 320, height: 180, seconds: 2, color: SampleMedia.demoRed)
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let found = await ProxyMaker.traits(of: track)
        let traits = try XCTUnwrap(found)
        let flag = JobFlag()
        do {
            try await MediaReadWorker().optimize(asset, id: track.trackID, audioIDs: [], names: [],
                                                 traits: traits, audioEnd: .zero, rate: .fps30, to: output,
                                                 flag: flag) { _ in flag.cancel() }
            XCTFail("Cancelled writer returned a finished movie")
        } catch ProxyFailure.cancelled {
            XCTAssertTrue(flag.isCancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testProxyKeepsTimingAndIsSmaller() async throws {
        let source = root.appendingPathComponent("big.mov")
        try await SampleMedia.makeVideo(at: source, width: 2560, height: 1440, seconds: 2, fps: 30, color: SampleMedia.demoRed)
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let trackFound = try await asset.loadTracks(withMediaType: .video).first
        let track = try XCTUnwrap(trackFound)
        let traitsFound = await ProxyMaker.traits(of: track)
        let traits = try XCTUnwrap(traitsFound)
        XCTAssertEqual(traits.width, 2560)
        XCTAssertEqual(traits.codec, .h264)
        XCTAssertTrue(ProxyPolicy.wantsProxy(traits, mode: .auto))
        let (transform, range, scale) = try await track.load(.preferredTransform, .timeRange, .naturalTimeScale)

        let proxyURL = root.appendingPathComponent("proxy.mov")
        try ProxyMaker.make(asset: asset, track: track, transform: transform, range: range, scale: scale, traits: traits,
                            longSide: ProxyPolicy.longSide, to: proxyURL, flag: JobFlag()) { _ in }
        let proxy = AVURLAsset(url: proxyURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let proxyTrackFound = try await proxy.loadTracks(withMediaType: .video).first
        let proxyTrack = try XCTUnwrap(proxyTrackFound)
        let (size, proxyRange) = try await proxyTrack.load(.naturalSize, .timeRange)
        XCTAssertEqual(size, CGSize(width: 1280, height: 720))
        XCTAssertEqual(proxyRange.start.seconds, range.start.seconds, accuracy: 0.0001)
        XCTAssertEqual(proxyRange.duration.seconds, range.duration.seconds, accuracy: 0.0001)
        // Every frame at the same time as in the original.
        let originalTimes = try XCTUnwrap(MediaOptimizer.frameTimes(asset: asset, track: track, limit: nil))
        let proxyTimes = try XCTUnwrap(MediaOptimizer.frameTimes(asset: proxy, track: proxyTrack, limit: nil))
        XCTAssertEqual(originalTimes.count, proxyTimes.count)
        for (a, b) in zip(originalTimes, proxyTimes) { XCTAssertEqual(a.seconds, b.seconds, accuracy: 0.0005) }
        XCTAssertFalse(FrameTiming.analyze(originalTimes)?.isVariable ?? true)
    }

    func testHDRProxyIsHEVCMain10TaggedAsTheFile() async throws {
        XCTAssertNil(ProxyMaker.hdrColorProperties(format: nil, transfer: .sdr))
        XCTAssertNil(ProxyMaker.hdrColorProperties(format: nil, transfer: nil))
        let pq = try XCTUnwrap(ProxyMaker.hdrColorProperties(format: nil, transfer: .pq))
        XCTAssertEqual(pq[AVVideoTransferFunctionKey] as? String, AVVideoTransferFunction_SMPTE_ST_2084_PQ)
        XCTAssertEqual(pq[AVVideoColorPrimariesKey] as? String, AVVideoColorPrimaries_ITU_R_2020)
        XCTAssertEqual(pq[AVVideoYCbCrMatrixKey] as? String, AVVideoYCbCrMatrix_ITU_R_2020)
        try XCTSkipUnless(RenderUnitJob.canWriteHEVC, "HEVC can't be written here")

        let source = root.appendingPathComponent("hdr-source.mov")
        try await SampleMedia.makeVideo(at: source, width: 1920, height: 1080, seconds: 1, fps: 30, color: SampleMedia.demoRed)
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let trackFound = try await asset.loadTracks(withMediaType: .video).first
        let track = try XCTUnwrap(trackFound)
        let traitsFound = await ProxyMaker.traits(of: track)
        var traits = try XCTUnwrap(traitsFound)
        // The maker goes by the tags it is given (a real HLG file gives these from its own format).
        traits.transfer = .hlg
        let hlg = try XCTUnwrap(ProxyMaker.hdrColorProperties(format: nil, transfer: .hlg))
        let (transform, range, scale) = try await track.load(.preferredTransform, .timeRange, .naturalTimeScale)
        let proxyURL = root.appendingPathComponent("hdr-proxy.mov")
        try ProxyMaker.make(asset: asset, track: track, transform: transform, range: range, scale: scale, traits: traits,
                            longSide: ProxyPolicy.longSide, hdrColor: hlg, to: proxyURL, flag: JobFlag()) { _ in }
        let proxy = AVURLAsset(url: proxyURL)
        let proxyTrackFound = try await proxy.loadTracks(withMediaType: .video).first
        let proxyTrack = try XCTUnwrap(proxyTrackFound)
        let formats = try await proxyTrack.load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_HEVC)
        let info = await MediaLibrary.colorInfo(of: proxyTrack)
        XCTAssertEqual(info?.transfer, .hlg)
        XCTAssertEqual(info?.primaries, .rec2020)
        let proxyTraitsFound = await ProxyMaker.traits(of: proxyTrack)
        let proxyTraits = try XCTUnwrap(proxyTraitsFound)
        XCTAssertTrue(proxyTraits.isHDR)
        XCTAssertEqual(proxyTraits.longSide, 1280)
    }

    func testCancelledProxyLeavesNothing() async throws {
        let source = root.appendingPathComponent("big.mov")
        try await SampleMedia.makeVideo(at: source, width: 2560, height: 1440, seconds: 1, fps: 30, color: SampleMedia.demoBlue)
        let asset = AVURLAsset(url: source)
        let trackFound = try await asset.loadTracks(withMediaType: .video).first
        let track = try XCTUnwrap(trackFound)
        let traitsFound = await ProxyMaker.traits(of: track)
        let traits = try XCTUnwrap(traitsFound)
        let (transform, range, scale) = try await track.load(.preferredTransform, .timeRange, .naturalTimeScale)
        let flag = JobFlag()
        flag.cancel()
        let url = root.appendingPathComponent("cancelled.mov")
        XCTAssertThrowsError(try ProxyMaker.make(asset: asset, track: track, transform: transform, range: range, scale: scale,
                                                 traits: traits, longSide: 1280, to: url, flag: flag) { _ in })
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    func testOpenedProxyIsDetachedOnlyUntilAReplacementIsInstalled() async throws {
        let source = root.appendingPathComponent("source.mov")
        try await SampleMedia.makeVideo(at: source, width: 320, height: 180, seconds: 1, color: SampleMedia.demoRed)
        let library = MediaLibrary(folder: root.appendingPathComponent("Media"))
        let item = try await library.importFile(at: source)
        let revision = try XCTUnwrap(library.entry(item.id)?.fileIdentity)
        let cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let proxy = cache.appendingPathComponent(MediaDerivativeKey.proxy(item, revision: revision))
        try FileManager.default.copyItem(at: source, to: proxy)
        let manager = MediaManager(library: library, projectFolder: root, cacheFolder: cache)
        manager.projectOpened([item])
        let deadline = Date().addingTimeInterval(5)
        while manager.status(item.id) != .ready, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(manager.status(item.id), .ready)
        let resolver = manager.previewResolver(.always)
        XCTAssertEqual(resolver.entry(item.id)?.asset.url.lastPathComponent, proxy.lastPathComponent)
        library.install(nil, for: item.id)
        XCTAssertEqual(resolver.entry(item.id)?.asset.url.lastPathComponent, proxy.lastPathComponent)
        try Data(contentsOf: source).write(to: library.url(item), options: .atomic)
        let replacement = await library.prepare(item)
        XCTAssertNotEqual(revision, replacement.fileIdentity)
        library.install(replacement, for: item.id)
        XCTAssertTrue(resolver.entry(item.id)?.asset === replacement.asset)
        XCTAssertTrue(manager.previewResolver(.always).entry(item.id)?.asset === replacement.asset)
        XCTAssertEqual(manager.status(item.id), .none)
    }

    func testResolverPrefersTheProxy() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        await library.open(project.media)
        let red = try XCTUnwrap(project.media.first { $0.name == "Red" })
        let blue = try XCTUnwrap(project.media.first { $0.name == "Blue" })
        let blueEntry = try XCTUnwrap(library.entry(blue.id))
        // A stand-in "proxy" for the red file: the blue one's picture. The placement and timing stay red's.
        let resolver = MediaResolver.originals(library).preferring { $0 == red.id ? blueEntry : nil }
        XCTAssertTrue(resolver.entry(red.id)?.asset === blueEntry.asset)
        XCTAssertTrue(resolver.entry(blue.id)?.asset === blueEntry.asset)

        let filler = await SampleMedia.filler()
        let original = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))
        let preview = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler, media: resolver))
        XCTAssertEqual(original.duration, preview.duration)
        XCTAssertEqual(original.videoComposition.instructions.count, preview.videoComposition.instructions.count)
    }

    func testUnusedMediaIsRemovedAndCounted() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        var project = try await SampleMedia.makeDemoProject(in: store)
        let spare = root.appendingPathComponent("Spare.mov")
        try await SampleMedia.makeVideo(at: spare, width: 320, height: 180, seconds: 1, color: SampleMedia.demoGreen)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let item = try await library.importFile(at: spare, name: "Spare")
        project.media.append(item)
        try store.save(project)

        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        let measured = await model.measureStorage()
        await MainActor.run {
            XCTAssertEqual(measured.media, model.storageUsed.media)
            XCTAssertEqual(model.mediaUsage[item.id], [])
            XCTAssertGreaterThan(model.storageUsed.media, 0)
            XCTAssertEqual(model.storageUsed.proxies, 0)
            XCTAssertEqual(model.removeUnusedMedia(), 1)
            XCTAssertNil(model.project.mediaItem(item.id))
            // Kept until nothing can bring it back.
            XCTAssertTrue(FileManager.default.fileExists(atPath: library.url(item).path))
            model.undo()
            XCTAssertNotNil(model.project.mediaItem(item.id))
            model.redo()
            model.close()
        }
        // Backgrounding closes the edit but retains its undo history. Another
        // window opening the saved project must keep that source available.
        let saved = try XCTUnwrap(store.savedProject(project.id))
        let again = await MainActor.run { EditorModel(project: saved, store: store) }
        await again.open()
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.url(item).path))
        await MainActor.run {
            model.release()
            again.release()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.url(item).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.url(saved.media[0]).path))
    }

    func testProjectBytesExcludeOtherProjectsAndIncludePartials() throws {
        let own = UUID()
        let ownName = ProxyCacheKey.fileName(mediaID: own, fileName: "scene.mov", byteCount: 111)
        let otherName = ProxyCacheKey.fileName(mediaID: UUID(), fileName: "other.mov", byteCount: 123)
        let finished = root.appendingPathComponent(ownName)
        let partial = root.appendingPathComponent(ProxyCacheKey.partialName(ownName))
        for url in [finished, partial, root.appendingPathComponent(otherName)] {
            try Data(repeating: 3, count: 8192).write(to: url)
        }
        let bytes = MediaManager.proxyBytes(in: root, ids: [own])
        XCTAssertGreaterThan(bytes, 0)
        XCTAssertEqual(bytes, MediaManager.size(of: finished) + MediaManager.size(of: partial))
    }

    func testCacheKeepsProxiesOutOfTheProjectFolder() {
        XCTAssertEqual(MediaManager.sharedCacheFolder.lastPathComponent, "Proxies")
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        XCTAssertFalse(MediaManager.sharedCacheFolder.path.hasPrefix(documents.path))
    }
}
