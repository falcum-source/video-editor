import XCTest
@testable import EditorCore

final class ProxyTests: XCTestCase {
    func testWhichMediaNeedProxies() {
        let hd = VideoTraits(width: 1920, height: 1080, framesPerSecond: 30, codec: .h264, bitsPerSecond: 16_000_000)
        let hdPortrait = VideoTraits(width: 1080, height: 1920, framesPerSecond: 60, codec: .hevc, bitsPerSecond: 20_000_000)
        let uhd = VideoTraits(width: 3840, height: 2160, framesPerSecond: 30, codec: .hevc, bitsPerSecond: 40_000_000)
        let hd120 = VideoTraits(width: 1920, height: 1080, framesPerSecond: 120, codec: .hevc)
        let hdr = VideoTraits(width: 1920, height: 1080, framesPerSecond: 30, codec: .hevc, bitsPerComponent: 10)
        let prores = VideoTraits(width: 1920, height: 1080, framesPerSecond: 25, codec: .prores)
        let fatHEVC = VideoTraits(width: 1920, height: 1080, framesPerSecond: 30, codec: .hevc, bitsPerSecond: 80_000_000)
        let small = VideoTraits(width: 1280, height: 720, framesPerSecond: 30)
        let ntsc120 = VideoTraits(width: 1280, height: 720, framesPerSecond: 120)

        XCTAssertFalse(ProxyPolicy.isHeavy(hd))
        XCTAssertFalse(ProxyPolicy.isHeavy(hdPortrait))
        XCTAssertTrue(ProxyPolicy.isHeavy(uhd))
        XCTAssertTrue(ProxyPolicy.isHeavy(hd120))
        XCTAssertTrue(ProxyPolicy.isHeavy(hdr))
        XCTAssertTrue(ProxyPolicy.isHeavy(prores))
        XCTAssertTrue(ProxyPolicy.isHeavy(fatHEVC))
        // 720p at 120 fps decodes easily: no proxy.
        XCTAssertFalse(ProxyPolicy.isHeavy(ntsc120))

        for t in [hd, uhd, hdr, small] { XCTAssertFalse(ProxyPolicy.wantsProxy(t, mode: .off)) }
        XCTAssertTrue(ProxyPolicy.wantsProxy(uhd, mode: .auto))
        XCTAssertFalse(ProxyPolicy.wantsProxy(hd, mode: .auto))
        XCTAssertTrue(ProxyPolicy.wantsProxy(hd, mode: .always))
        // A file no larger than a proxy gains nothing from one.
        XCTAssertFalse(ProxyPolicy.wantsProxy(small, mode: .always))
        XCTAssertFalse(ProxyPolicy.wantsProxy(VideoTraits(width: 0, height: 0), mode: .always))
        XCTAssertTrue(ProxyMode.auto.usesProxies)
        XCTAssertFalse(ProxyMode.off.usesProxies)
    }

    func testProxySizeKeepsShapeAndIsEven() {
        XCTAssertTrue(ProxyPolicy.proxySize(width: 3840, height: 2160) == (1280, 720))
        XCTAssertTrue(ProxyPolicy.proxySize(width: 2160, height: 3840) == (720, 1280))
        XCTAssertTrue(ProxyPolicy.proxySize(width: 3840, height: 2160, longSide: 960) == (960, 540))
        // Cinema 4K: 4096 × 2160 → 1280 × 675, rounded to even.
        let dci = ProxyPolicy.proxySize(width: 4096, height: 2160)
        XCTAssertEqual(dci.width, 1280)
        XCTAssertEqual(dci.height % 2, 0)
        XCTAssertEqual(Double(dci.width) / Double(dci.height), 4096.0 / 2160, accuracy: 0.01)
        // Never larger than the file.
        XCTAssertTrue(ProxyPolicy.proxySize(width: 640, height: 480) == (640, 480))
        XCTAssertTrue(ProxyPolicy.proxySize(width: 0, height: 480) == (0, 0))
        XCTAssertEqual(ProxyPolicy.keyFrameInterval(framesPerSecond: 30), 15)
        XCTAssertEqual(ProxyPolicy.keyFrameInterval(framesPerSecond: 0), 15)
        XCTAssertEqual(ProxyPolicy.keyFrameInterval(framesPerSecond: 1), 1)
        let rate = ProxyPolicy.proxyBitsPerSecond(width: 1280, height: 720, framesPerSecond: 30)
        XCTAssertTrue((2_000_000...12_000_000).contains(rate))
        XCTAssertEqual(ProxyPolicy.proxyBitsPerSecond(width: 1280, height: 720, framesPerSecond: 240), 12_000_000)
    }

    func testCacheKeys() {
        let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let name = ProxyCacheKey.fileName(mediaID: id, fileName: "A.mov", byteCount: 1000)
        // Stable: the same on every run (a saved proxy is found again).
        XCTAssertEqual(name, ProxyCacheKey.fileName(mediaID: id, fileName: "A.mov", byteCount: 1000))
        XCTAssertEqual(ProxyCacheKey.fingerprint(""), "cbf29ce484222325")
        XCTAssertEqual(ProxyCacheKey.fingerprint("a"), "af63dc4c8601ec8c")
        XCTAssertTrue(name.hasPrefix(id.uuidString + "-"))
        XCTAssertTrue(name.hasSuffix("-v\(ProxyPolicy.version)-1280.mov"))
        // Another file, size or proxy size: another proxy.
        XCTAssertNotEqual(name, ProxyCacheKey.fileName(mediaID: id, fileName: "B.mov", byteCount: 1000))
        XCTAssertNotEqual(name, ProxyCacheKey.fileName(mediaID: id, fileName: "A.mov", byteCount: 1001))
        XCTAssertNotEqual(name, ProxyCacheKey.fileName(mediaID: id, fileName: "A.mov", byteCount: 1000, longSide: 960))
        XCTAssertNotEqual(name, ProxyCacheKey.fileName(mediaID: UUID(), fileName: "A.mov", byteCount: 1000))
        // An HDR proxy is named apart (the SDR ones made of HDR files before are made anew) and still belongs.
        let hdr = ProxyCacheKey.fileName(mediaID: id, fileName: "A.mov", byteCount: 1000, hdr: true)
        XCTAssertNotEqual(name, hdr)
        XCTAssertTrue(hdr.hasSuffix("-v\(ProxyPolicy.version)-hdr-1280.mov"))
        XCTAssertTrue(ProxyCacheKey.belongs(hdr, to: id))
        XCTAssertEqual(ProxyCacheKey.mediaID(of: hdr), id)
        XCTAssertTrue(VideoTraits(width: 3840, height: 2160, bitsPerComponent: 10, transfer: .hlg).isHDR)
        XCTAssertFalse(VideoTraits(width: 3840, height: 2160).isHDR)
        XCTAssertFalse(VideoTraits(width: 3840, height: 2160, transfer: .sdr).isHDR)

        let partial = ProxyCacheKey.partialName(name)
        XCTAssertTrue(ProxyCacheKey.isPartial(partial))
        XCTAssertFalse(ProxyCacheKey.isPartial(name))
        XCTAssertTrue(ProxyCacheKey.belongs(partial, to: id))
        XCTAssertFalse(ProxyCacheKey.belongs(name, to: UUID()))
        XCTAssertEqual(ProxyCacheKey.mediaID(of: name), id)
        XCTAssertEqual(ProxyCacheKey.mediaID(of: partial), id)
        XCTAssertNil(ProxyCacheKey.mediaID(of: "thumbs.db"))
    }

    func testFrameTiming() throws {
        // Constant 30 fps from a start that isn't zero, given out of order (decode order).
        let frame = FrameRate.fps30.frame
        var steady = (0..<60).map { Time(flicks: 1000 + Int64($0) * frame.flicks) }
        steady.swapAt(3, 4)
        let even = try XCTUnwrap(FrameTiming.analyze(steady))
        XCTAssertFalse(even.isVariable)
        XCTAssertEqual(even.suggestedRate, .fps30)
        XCTAssertEqual(even.frames, 60)

        // NTSC stays NTSC.
        let ntsc = (0..<60).map { FrameRate.ntsc30.time(ofFrame: Int64($0)) }
        XCTAssertEqual(FrameTiming.analyze(ntsc)?.suggestedRate, .ntsc30)
        XCTAssertFalse(FrameTiming.analyze(ntsc)!.isVariable)

        // A screen recording: 60 fps with long pauses and bursts.
        var t = Time.zero, wobbly: [Time] = []
        for i in 0..<120 {
            wobbly.append(t)
            t += i % 7 == 0 ? Time(seconds: 0.1) : FrameRate.fps60.frame
        }
        let vfr = try XCTUnwrap(FrameTiming.analyze(wobbly))
        XCTAssertTrue(vfr.isVariable)
        XCTAssertEqual(vfr.suggestedRate, .fps60)

        // Too little to say.
        XCTAssertNil(FrameTiming.analyze([.zero]))
        XCTAssertNil(FrameTiming.analyze([.zero, .zero]))
        XCTAssertFalse(FrameTiming.analyze([.zero, frame, frame + frame])!.isVariable)
    }

    func testConstantRateMap() {
        let s = { (x: Double) in Time(seconds: x) }
        // Frames at 0, 0.1, 0.15, 0.4: a 10 fps copy repeats and skips frames to stay in time.
        let source = [s(0), s(0.1), s(0.15), s(0.4)]
        let map = FrameTiming.constantRateMap(sourceTimes: source, start: .zero, duration: s(0.5), rate: FrameRate(10))
        XCTAssertEqual(map, [0, 1, 2, 2, 3])
        // A start before the first frame shows the first frame.
        XCTAssertEqual(FrameTiming.constantRateMap(sourceTimes: [s(0.05), s(0.2)], start: .zero, duration: s(0.2),
                                                   rate: FrameRate(10)), [0, 0])
        XCTAssertEqual(FrameTiming.constantRateMap(sourceTimes: [], start: .zero, duration: s(1), rate: .fps30), [])
        XCTAssertEqual(FrameTiming.constantRateMap(sourceTimes: source, start: .zero, duration: .zero, rate: .fps30), [])
        // NTSC: as many frames as fit, rounded up.
        XCTAssertEqual(FrameTiming.constantRateMap(sourceTimes: source, start: .zero, duration: s(1), rate: .ntsc30).count, 30)
    }

    func testMediaUsageAndRemovingUnused() throws {
        var p = Project(name: "P")
        let used = MediaItem(name: "used", kind: .video, fileName: "u.mov", duration: Time(seconds: 10), width: 1920, height: 1080)
        let unused = MediaItem(name: "unused", kind: .video, fileName: "n.mov", duration: Time(seconds: 10))
        let title = MediaItem(name: "Title", kind: .title, fileName: "", duration: .zero)
        p.media = [used, unused, title]
        let a = try p.insert(media: used.id, inTrack: p.tracks[0].id, at: .zero)
        let b = try p.insert(media: used.id, inTrack: p.tracks[0].id, at: Time(seconds: 20))
        p.sourceMarks = [SourceMarks(mediaID: unused.id, inPoint: .zero), SourceMarks(mediaID: used.id, inPoint: .zero)]

        let usage = p.mediaUsage
        XCTAssertEqual(usage[used.id]?.map(\.clipID).sorted { $0.uuidString < $1.uuidString },
                       [a.id, b.id].sorted { $0.uuidString < $1.uuidString })
        XCTAssertEqual(usage[used.id]?.first?.trackID, p.tracks[0].id)
        XCTAssertEqual(usage[unused.id], [])
        XCTAssertEqual(p.unusedMedia.map(\.id), [unused.id, title.id])

        let removed = p.removeUnusedMedia()
        XCTAssertEqual(removed.map(\.id), [unused.id, title.id])
        XCTAssertEqual(p.media.map(\.id), [used.id])
        XCTAssertEqual(p.sourceMarks.map(\.mediaID), [used.id])
        XCTAssertTrue(p.problems().isEmpty)
        XCTAssertEqual(p.removeUnusedMedia(), [])

        XCTAssertEqual(StorageUse(media: 5, proxies: 3, caches: 2, other: 1).total, 11)
    }
}
