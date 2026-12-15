import XCTest
@testable import EditorCore

final class HDRTests: XCTestCase {
    private func s(_ seconds: Double) -> Time { Time(seconds: seconds) }

    private func video(_ name: String, _ color: MediaColorInfo?, rate: FrameRate = .fps30) -> MediaItem {
        var item = MediaItem(name: name, kind: .video, fileName: "\(name).mov", duration: s(10), width: 1920,
                             height: 1080, frameRate: rate)
        item.color = color
        return item
    }

    private let hlg = MediaColorInfo(transfer: .hlg, primaries: .rec2020, dolbyVision: true, bitDepth: 10)
    private let pq = MediaColorInfo(transfer: .pq, primaries: .rec2020, bitDepth: 10)

    // MARK: Detection

    func testDetectsTransferFunctionsAndPrimaries() {
        let iphone = MediaColorInfo.detect(transferFunction: "ITU_R_2100_HLG", primaries: "ITU_R_2020",
                                           dolbyVision: true, bitDepth: 10)
        XCTAssertEqual(iphone, MediaColorInfo(transfer: .hlg, primaries: .rec2020, dolbyVision: true, bitDepth: 10))
        XCTAssertTrue(iphone.isHDR)
        XCTAssertEqual(MediaColorInfo.detect(transferFunction: "SMPTE_ST_2084_PQ", primaries: "ITU_R_2020").transfer, .pq)
        let sdr = MediaColorInfo.detect(transferFunction: "ITU_R_709_2", primaries: "ITU_R_709_2")
        XCTAssertEqual(sdr, .sdr)
        XCTAssertFalse(sdr.isHDR)
        XCTAssertEqual(MediaColorInfo.detect(transferFunction: nil, primaries: "P3_D65").primaries, .p3)
        // Nothing said: SDR, Rec. 709.
        XCTAssertEqual(MediaColorInfo.detect(transferFunction: nil, primaries: nil), .sdr)
        // HDR without primaries: BT.2020, which HDR always is.
        XCTAssertEqual(MediaColorInfo.detect(transferFunction: "ITU_R_2100_HLG", primaries: nil).primaries, .rec2020)
        // Dolby Vision with no transfer function of its own (profile 5): PQ.
        XCTAssertEqual(MediaColorInfo.detect(transferFunction: nil, primaries: nil, dolbyVision: true).transfer, .pq)
        XCTAssertEqual(hlg.title, "HDR (Dolby Vision, HLG)")
        XCTAssertEqual(pq.title, "HDR (PQ)")
    }

    // MARK: Saved files

    func testOldFilesDecodeAsSDRAndSDRFilesStayAsTheyWere() throws {
        var p = Project(name: "Old")
        p.media = [video("a", nil)]
        let data = try ProjectFile.encode(p)
        let text = String(decoding: data, as: UTF8.self)
        // Nothing new in an SDR project's file (the Windows app writes the same).
        XCTAssertFalse(text.contains("dynamicRange"))
        XCTAssertFalse(text.contains("toneMapping"))
        XCTAssertFalse(text.contains("\"color\":{\"dolby"))
        let back = try ProjectFile.decode(data)
        XCTAssertEqual(back.settings.dynamicRange, .sdr)
        XCTAssertFalse(back.settings.dynamicRangeChosen)
        XCTAssertNil(back.media[0].color)
        XCTAssertEqual(back, p)
    }

    func testHDRSettingsRoundTrip() throws {
        var p = Project(name: "HDR")
        p.media = [video("a", hlg)]
        let clip = try p.insert(media: p.media[0].id, inTrack: p.videoTracks[0].id, at: .zero)
        try p.setToneMapping(.highlights, for: clip.id)
        p.setDynamicRange(.pq)
        let back = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(back, p)
        XCTAssertEqual(back.settings.dynamicRange, .pq)
        XCTAssertTrue(back.settings.dynamicRangeChosen)
        XCTAssertEqual(back.media[0].color, hlg)
        XCTAssertEqual(back.clip(clip.id)?.toneMapping, .highlights)
    }

    // MARK: Suggesting HDR

    func testFirstHDRVideoSuggestsHDR() throws {
        var p = Project(name: "Suggest")
        XCTAssertNil(p.suggestedDynamicRange)
        let item = video("iphone", hlg, rate: .ntsc60)
        p.media = [item]
        // Only once it is on the timeline.
        XCTAssertNil(p.suggestedDynamicRange)
        // The frame-rate rule is unchanged, and leaves the dynamic range alone.
        p.matchFirstVideo(item)
        XCTAssertEqual(p.settings.dynamicRange, .sdr)
        _ = try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: .zero)
        XCTAssertEqual(p.suggestedDynamicRange, .hlg)

        // Picked (HDR or SDR): nothing more to suggest.
        var accepted = p
        XCTAssertTrue(accepted.setDynamicRange(.hlg))
        XCTAssertNil(accepted.suggestedDynamicRange)
        var declined = p
        XCTAssertTrue(declined.setDynamicRange(.sdr))
        XCTAssertNil(declined.suggestedDynamicRange)
        XCTAssertFalse(declined.setDynamicRange(.sdr))
    }

    func testSuggestionFollowsTheFirstVideoOnly() throws {
        var p = Project(name: "Mixed")
        let sdr = video("sdr", .sdr), hdr = video("hdr", pq), old = video("old", nil)
        p.media = [sdr, hdr, old]
        let v1 = p.videoTracks[0].id
        _ = try p.insert(media: sdr.id, inTrack: v1, at: .zero)
        _ = try p.insert(media: hdr.id, inTrack: v1, at: s(10))
        XCTAssertNil(p.suggestedDynamicRange, "the first video is SDR")
        XCTAssertEqual(p.firstVideoItem?.id, sdr.id)

        var q = Project(name: "PQ first")
        q.media = [hdr, old]
        _ = try q.insert(media: old.id, inTrack: q.videoTracks[0].id, at: s(5))
        XCTAssertNil(q.suggestedDynamicRange, "a video never read counts as SDR")
        let v2 = q.addTrack(.video)
        _ = try q.insert(media: hdr.id, inTrack: v2, at: .zero)
        XCTAssertEqual(q.firstVideoItem?.id, hdr.id)
        XCTAssertEqual(q.suggestedDynamicRange, .pq)
    }

    // MARK: Pipelines

    func testColorPipeline() throws {
        var p = Project(name: "Pipe")
        XCTAssertEqual(p.colorPipeline(), .sdr)
        let sdr = video("sdr", .sdr), hdr = video("hdr", hlg)
        p.media = [sdr, hdr]
        let v1 = p.videoTracks[0].id
        _ = try p.insert(media: sdr.id, inTrack: v1, at: .zero)
        XCTAssertEqual(p.colorPipeline(), .sdr)
        XCTAssertFalse(p.hasHDRClips)
        let clip = try p.insert(media: hdr.id, inTrack: v1, at: s(10))
        XCTAssertTrue(p.hasHDRClips)
        // Automatic: the system brings HDR down, the fast path stays.
        XCTAssertEqual(p.colorPipeline(), .sdr)
        try p.setToneMapping(.automatic, for: clip.id)
        XCTAssertNil(p.clip(clip.id)?.toneMapping)
        try p.setToneMapping(.natural, for: clip.id)
        XCTAssertEqual(p.colorPipeline(), .sdrToneMapped)
        // A method on an SDR clip changes nothing.
        try p.setToneMapping(nil, for: clip.id)
        let first = try XCTUnwrap(p.tracks[0].clips.first)
        try p.setToneMapping(.clip, for: first.id)
        XCTAssertEqual(p.colorPipeline(), .sdr)

        p.setDynamicRange(.hlg)
        XCTAssertEqual(p.colorPipeline(), .hdr(.hlg))
        XCTAssertTrue(p.colorPipeline().isHDR)
        // An SDR export of an HDR project.
        XCTAssertEqual(p.colorPipeline(output: .sdr), .sdr)
        XCTAssertEqual(p.colorPipeline(output: .pq), .hdr(.pq))
        XCTAssertThrowsError(try p.setToneMapping(.clip, for: UUID()))
    }

    func testToneMappingOnALockedTrackIsRefused() throws {
        var p = Project(name: "Locked")
        p.media = [video("hdr", hlg)]
        let clip = try p.insert(media: p.media[0].id, inTrack: p.videoTracks[0].id, at: .zero)
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.setToneMapping(.clip, for: clip.id)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
    }

    // MARK: Tone mapping

    func testToneMappingCurves() {
        for method in HDRToneMapping.allCases {
            // Below the knee nothing changes.
            XCTAssertEqual(method.curve(0), 0)
            XCTAssertEqual(method.curve(0.25), 0.25, accuracy: 1e-12)
            // Never above 1, and always rising.
            var last = -1.0
            for i in 0...400 {
                let x = Double(i) * 0.05
                let y = method.curve(x)
                XCTAssertLessThanOrEqual(y, 1, "\(method) \(x)")
                XCTAssertGreaterThanOrEqual(y, last - 1e-12, "\(method) \(x)")
                last = y
            }
            XCTAssertLessThanOrEqual(method.curve(.infinity), 1)
        }
        // Clip: SDR exactly, highlights cut.
        XCTAssertEqual(HDRToneMapping.clip.curve(0.9), 0.9)
        XCTAssertEqual(HDRToneMapping.clip.curve(3), 1)
        // Natural: reference white lands about 91% (not washed out), the HLG peak is nearly white but not clipped,
        // and detail between them is kept.
        let white = HDRToneMapping.natural.curve(1)
        XCTAssertEqual(white, 0.908, accuracy: 0.001)
        let peak = HDRToneMapping.natural.curve(HDRMath.peak(.hlg))
        XCTAssertGreaterThan(peak, 0.99)
        XCTAssertLessThan(HDRToneMapping.natural.curve(2), HDRToneMapping.natural.curve(3))
        // Automatic, drawn by the engine, is natural.
        XCTAssertEqual(HDRToneMapping.automatic.curve(1.7), HDRToneMapping.natural.curve(1.7))
        // Keep highlights rolls off earlier: darker white, more room above.
        XCTAssertLessThan(HDRToneMapping.highlights.curve(1), white)
        // Smooth at the knee: the slope is 1 on both sides.
        let k = HDRToneMapping.natural.knee, e = 1e-6
        XCTAssertEqual((HDRToneMapping.natural.curve(k + e) - HDRToneMapping.natural.curve(k)) / e, 1, accuracy: 1e-4)
    }

    func testToneMappingKeepsHue() {
        let sky = (0.6, 1.2, 3.0)
        let out = HDRToneMapping.natural.map(sky)
        XCTAssertLessThanOrEqual(max(out.0, out.1, out.2), 1)
        XCTAssertEqual(out.0 / out.2, sky.0 / sky.2, accuracy: 1e-12)
        XCTAssertEqual(out.1 / out.2, sky.1 / sky.2, accuracy: 1e-12)
        let black = HDRToneMapping.natural.map((0, 0, 0))
        XCTAssertEqual(black.0, 0)
        // A colour inside SDR below the knee is untouched.
        let dark = HDRToneMapping.natural.map((0.1, 0.5, 0.2))
        XCTAssertEqual(dark.1, 0.5, accuracy: 1e-12)
    }

    // MARK: Transfer functions

    func testReferenceWhiteLandsWhereBT2408PutsIt() {
        // 203 nits: 75% HLG on a 1000-nit display, 58% PQ.
        let h = HDRMath.hlgEncode((1, 1, 1))
        XCTAssertEqual(h.0, 0.75, accuracy: 0.001)
        XCTAssertEqual(h.1, h.0, accuracy: 1e-12)
        let p = HDRMath.pqEncode((1, 1, 1))
        XCTAssertEqual(p.0, 0.5807, accuracy: 0.001)
        // Their peaks.
        XCTAssertEqual(HDRMath.hlgEncode((HDRMath.peak(.hlg), HDRMath.peak(.hlg), HDRMath.peak(.hlg))).0, 1, accuracy: 1e-6)
        XCTAssertEqual(HDRMath.pqEncode(nits: 10_000), 1, accuracy: 1e-9)
        XCTAssertEqual(HDRMath.pqEncode(nits: 0), 0, accuracy: 1e-6)
        XCTAssertEqual(HDRMath.pqDecode(1), 10_000, accuracy: 1e-6)
    }

    func testTransferFunctionsRoundTrip() {
        for v in stride(from: 0.0, through: 1.0, by: 0.05) {
            XCTAssertEqual(HDRMath.hlgOETF(HDRMath.hlgInverseOETF(v)), v, accuracy: 1e-9)
            XCTAssertEqual(HDRMath.pqEncode(nits: HDRMath.pqDecode(v)), v, accuracy: 1e-6)
        }
        // The OETF's two halves meet at 1/12.
        XCTAssertEqual(HDRMath.hlgOETF(1.0 / 12), 0.5, accuracy: 1e-9)
        XCTAssertEqual(HDRMath.hlgOETF(1.0 / 12 + 1e-9), 0.5, accuracy: 1e-6)
        let colours: [(Double, Double, Double)] = [(0.2, 0.5, 0.7), (0.75, 0.75, 0.75), (0.9, 0.1, 0.3), (0.05, 0.05, 0.6)]
        for c in colours {
            let lin = HDRMath.hlgDecode(c)
            let back = HDRMath.hlgEncode(lin)
            XCTAssertEqual(back.0, c.0, accuracy: 1e-6)
            XCTAssertEqual(back.1, c.1, accuracy: 1e-6)
            XCTAssertEqual(back.2, c.2, accuracy: 1e-6)
            let pq = HDRMath.pqEncode(HDRMath.pqDecode(c))
            XCTAssertEqual(pq.0, c.0, accuracy: 1e-9)
            XCTAssertEqual(pq.2, c.2, accuracy: 1e-9)
        }
        // HLG's 75% grey decodes to reference white.
        XCTAssertEqual(HDRMath.hlgDecode((0.75, 0.75, 0.75)).1, 1, accuracy: 0.002)
        XCTAssertEqual(HDRMath.hlgDecode((0, 0, 0)).0, 0)
    }

    func testGradingKeepsHighlights() {
        let invert: (Double) -> Double = { 1 - $0 }
        // SDR values: as the grade makes them.
        XCTAssertEqual(HDRMath.gradeKeepingHighlights(0.3, invert), 0.7, accuracy: 1e-12)
        // A highlight: the graded white plus what was above it.
        XCTAssertEqual(HDRMath.gradeKeepingHighlights(2.5, { $0 * 0.9 }), 0.9 + 1.5, accuracy: 1e-12)
        XCTAssertEqual(HDRMath.gradeKeepingHighlights(-0.2, { $0 }), 0)
    }

    // MARK: Export

    func testExportDynamicRange() throws {
        var p = Project(name: "Export")
        p.media = [video("hdr", hlg)]
        _ = try p.insert(media: p.media[0].id, inTrack: p.videoTracks[0].id, at: .zero)
        // An SDR project: SDR, whatever the codec.
        XCTAssertEqual(try ExportSettings(codec: .hevc).resolved(for: p).dynamicRange, .sdr)

        p.setDynamicRange(.hlg)
        let hevc = try ExportSettings(codec: .hevc).resolved(for: p)
        XCTAssertEqual(hevc.dynamicRange, .hlg)
        XCTAssertEqual(hevc.colorPipeline(for: p), .hdr(.hlg))
        XCTAssertEqual(try ExportSettings(codec: .proRes422HQ).resolved(for: p).dynamicRange, .hlg)
        // H.264 as the project: SDR (the presets keep working).
        let h264 = try ExportSettings(codec: .h264).resolved(for: p)
        XCTAssertEqual(h264.dynamicRange, .sdr)
        XCTAssertEqual(h264.colorPipeline(for: p), .sdr)
        // H.264 asked for HDR by name: refused, with a reason.
        XCTAssertThrowsError(try ExportSettings(codec: .h264, dynamicRange: .pq).resolved(for: p)) {
            XCTAssertEqual($0 as? ExportSettingsError, .hdrNeedsCodec(.h264))
            XCTAssertNotNil(($0 as? ExportSettingsError)?.errorDescription)
        }
        // SDR out of an HDR project, and PQ out of an HLG one.
        XCTAssertEqual(try ExportSettings(codec: .hevc, dynamicRange: .sdr).resolved(for: p).dynamicRange, .sdr)
        XCTAssertEqual(try ExportSettings(codec: .hevc, dynamicRange: .pq).resolved(for: p).dynamicRange, .pq)
        // An HDR export gets a quarter more bits; the estimate follows.
        let sdrBits = try ExportSettings(codec: .hevc, dynamicRange: .sdr).resolved(for: p).videoBitsPerSecond
        XCTAssertEqual(Double(hevc.videoBitsPerSecond), Double(sdrBits) * ExportSettings.hdrBitrateFactor, accuracy: 2)
        XCTAssertGreaterThan(ExportSettings(codec: .hevc).estimatedFileSize(duration: s(10), project: p.settings),
                             ExportSettings(codec: .hevc, dynamicRange: .sdr).estimatedFileSize(duration: s(10), project: p.settings))
        // A chosen bitrate is kept as it is.
        let fixed = try ExportSettings(codec: .hevc, bitrate: .custom(mbps: 20)).resolved(for: p)
        XCTAssertEqual(fixed.videoBitsPerSecond, 20_000_000)
    }

    func testExportSettingsDecodeWithoutDynamicRange() throws {
        let old = #"{"codec":"hevc","fileType":"mov"}"#
        let settings = try JSONDecoder().decode(ExportSettings.self, from: Data(old.utf8))
        XCTAssertEqual(settings.dynamicRange, .project)
        let back = try JSONDecoder().decode(ExportSettings.self, from: JSONEncoder().encode(ExportSettings(dynamicRange: .hlg)))
        XCTAssertEqual(back.dynamicRange, .hlg)
    }

    func testCodecsThatCarryHDR() {
        XCTAssertEqual(ExportCodec.allCases.filter(\.supportsHDR), [.hevc, .proRes422, .proRes422HQ])
    }

    // MARK: Render cache

    func testRenderCacheNamesChangeWithTheColorPipeline() throws {
        var p = Project(name: "Cache", settings: ProjectSettings(width: 1920, height: 1080, frameRate: .fps30))
        p.media = [video("hdr", hlg)]
        let clip = try p.insert(media: p.media[0].id, inTrack: p.videoTracks[0].id, at: .zero)
        _ = try p.addEffect(.removeBackground, to: clip.id)
        let settings = RenderCacheSettings(width: 960, height: 540, salt: "hdr")
        func name(_ p: Project) -> String? { RenderCachePlan.units(p, settings: settings).first?.hash }
        let sdr = try XCTUnwrap(name(p))
        var hdr = p
        hdr.setDynamicRange(.hlg)
        XCTAssertNotEqual(name(hdr), sdr)
        var mapped = p
        try mapped.setToneMapping(.clip, for: clip.id)
        XCTAssertNotEqual(name(mapped), sdr)
        XCTAssertNotEqual(name(mapped), name(hdr))
        // Picking SDR by name draws as before: the same name.
        var chosen = p
        chosen.setDynamicRange(.sdr)
        XCTAssertEqual(name(chosen), sdr)
    }
}
