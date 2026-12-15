import XCTest
@testable import EditorCore

/// A wide 1080p30 project with a video of `seconds` on the first track.
private func project(seconds: Double, width: Int = 1920, height: Int = 1080) throws -> Project {
    var p = Project(name: "Clips", settings: ProjectSettings(width: width, height: height, frameRate: .fps30))
    let video = MediaItem(name: "game", kind: .video, fileName: "game.mov", duration: s(seconds), width: width,
                          height: height, frameRate: .fps30, hasAudio: true)
    p.media = [video]
    try p.append(media: video.id, toTrack: p.tracks[0].id)
    return p
}

final class ExportSizeTargetTests: XCTestCase {
    func testDiscordTenMegabytesForAMinute() throws {
        let p = try project(seconds: 60)
        let settings = PlatformPreset.discord10.settings
        let r = try settings.resolved(for: p)
        // 9.5 MB of budget (5% headroom) over 60 s, less 1% container: about 1.25 Mbit/s in all.
        XCTAssertEqual(r.audio, .aac(.kbps128), "a tight budget takes the sound down to 128 kbit/s")
        XCTAssertEqual(Double(r.videoBitsPerSecond), 76e6 / 1.01 / 60 - 128_000, accuracy: 1)
        XCTAssertEqual(r.width, 1280); XCTAssertEqual(r.height, 720)
        XCTAssertLessThanOrEqual(r.estimatedFileSize, 10_000_000)
        XCTAssertGreaterThan(r.estimatedFileSize, 9_000_000, "the budget is used, not wasted")
        XCTAssertEqual(Double(settings.estimatedFileSize(duration: s(60), project: p.settings)), Double(r.estimatedFileSize), accuracy: 1)
    }

    func testLongVideosStepTheSizeDown() throws {
        let p = try project(seconds: 180)
        let r = try PlatformPreset.discord10.settings.resolved(for: p)
        // 0.29 Mbit/s is too thin for 720p, 540p and 480p at 30 fps: 640 × 360.
        XCTAssertEqual([r.width, r.height], [640, 360])
        XCTAssertLessThanOrEqual(r.estimatedFileSize, 10_000_000)
        // Without stepping down the size stays as asked.
        var keep = PlatformPreset.discord10.settings
        keep.sizeTarget?.lowerResolutionIfNeeded = false
        let kept = try keep.resolved(for: p)
        XCTAssertEqual([kept.width, kept.height], [1280, 720])
        XCTAssertEqual(kept.videoBitsPerSecond, r.videoBitsPerSecond)
    }

    func testVerticalProjectsKeepTheirShapeWhenStepping() {
        XCTAssertEqual(ExportSizeTarget.stepDown(width: 1080, height: 1920).map { [$0.0, $0.1] }, [720, 1280])
        XCTAssertEqual(ExportSizeTarget.stepDown(width: 1920, height: 1080).map { [$0.0, $0.1] }, [1280, 720])
        XCTAssertEqual(ExportSizeTarget.stepDown(width: 3840, height: 2160).map { [$0.0, $0.1] }, [2560, 1440])
        XCTAssertEqual(ExportSizeTarget.stepDown(width: 1080, height: 1080).map { [$0.0, $0.1] }, [720, 720])
        XCTAssertNil(ExportSizeTarget.stepDown(width: 640, height: 360))
        XCTAssertNil(ExportSizeTarget.stepDown(width: 320, height: 180))
        let odd = ExportSizeTarget.stepDown(width: 1920, height: 804)!
        XCTAssertEqual(odd.0 % 2, 0); XCTAssertEqual(odd.1 % 2, 0)
    }

    func testTooSmallATargetIsRefusedWithTheMinimum() throws {
        let p = try project(seconds: 600)
        XCTAssertThrowsError(try PlatformPreset.discord10.settings.resolved(for: p)) { error in
            guard case .targetSizeTooSmall(let target, let minimum)? = error as? ExportSettingsError else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(target, 10_000_000)
            // (150 + 128) kbit/s for 600 s, +1%, over 95%: about 22 MB.
            XCTAssertEqual(Double(minimum), 278_000.0 * 600 / 8 * 1.01 / 0.95, accuracy: 10)
            XCTAssertNotNil((error as? LocalizedError)?.errorDescription)
        }
        // The estimate says what it would at least take instead of crashing.
        let estimate = PlatformPreset.discord10.settings.estimatedFileSize(duration: s(600), project: p.settings)
        XCTAssertGreaterThan(estimate, 10_000_000)
        // A shorter range fits.
        var part = PlatformPreset.discord10.settings
        part.range = .range(TimeRange(start: s(10), duration: s(30)))
        XCTAssertEqual(try part.resolved(for: p).range.duration, s(30))
    }

    func testATargetIsACeilingNotAFill() throws {
        // 5 s at 500 MB would be 760 Mbit/s: the preset's own 12 Mbit/s is kept.
        let p = try project(seconds: 5)
        let r = try PlatformPreset.discord500.settings.resolved(for: p)
        XCTAssertEqual(r.videoBitsPerSecond, 12_000_000)
        XCTAssertEqual(r.audio, .aac(.kbps192))
        XCTAssertEqual([r.width, r.height], [1920, 1080])
    }

    func testProResIgnoresTheTarget() throws {
        let p = try project(seconds: 60)
        var settings = ExportPreset.proResMaster.settings
        settings.sizeTarget = .megabytes(10)
        let r = try settings.resolved(for: p)
        XCTAssertGreaterThan(r.estimatedFileSize, 100_000_000)
    }

    func testSecondPassCorrection() {
        let target = ExportSizeTarget.megabytes(10)
        XCTAssertNil(target.corrected(actualBytes: 9_900_000), "a file that fits needs no second pass")
        XCTAssertNil(target.corrected(actualBytes: 0))
        let next = target.corrected(actualBytes: 11_000_000)!
        XCTAssertEqual(next.correction, 10.0 / 11 * 0.97, accuracy: 1e-9)
        XCTAssertLessThan(next.budgetBytes, target.budgetBytes)
        // Never below a tenth, never above one.
        XCTAssertEqual(target.corrected(actualBytes: 1_000_000_000)!.correction, 0.1)
        var odd = target; odd.correction = .nan; odd.headroom = 7
        XCTAssertEqual(odd.budgetBytes, 10_000_000 * 0.5, accuracy: 1)
    }

    func testBitsPerPixelAndMegabytes() {
        XCTAssertEqual(ExportSizeTarget.bitsPerPixel(6_220_800, width: 1920, height: 1080, fps: 30), 0.1, accuracy: 1e-9)
        XCTAssertEqual(ExportSizeTarget.megabytes(9.5).bytes, 9_500_000)
        XCTAssertEqual(ExportSettingsError.megabytes(9_500_000), "9.5 MB")
        XCTAssertEqual(ExportSettingsError.megabytes(500_000_000), "500 MB")
    }

    func testOldSettingsDecodeWithoutATarget() throws {
        let old = #"{"codec":"h264","resolution":{"project":{}},"frameRate":"project","bitrate":{"auto":{"_0":"high"}},"keyframeInterval":2,"audio":{"aac":{"_0":256}},"range":{"whole":{}},"fileType":"mp4"}"#
        let settings = try JSONDecoder().decode(ExportSettings.self, from: Data(old.utf8))
        XCTAssertNil(settings.sizeTarget)
        let target = try JSONDecoder().decode(ExportSizeTarget.self, from: Data(#"{"bytes":50000000}"#.utf8))
        XCTAssertEqual(target, ExportSizeTarget(bytes: 50_000_000))
        var withTarget = ExportSettings(); withTarget.sizeTarget = .megabytes(50)
        let back = try JSONDecoder().decode(ExportSettings.self, from: JSONEncoder().encode(withTarget))
        XCTAssertEqual(back, withTarget)
    }
}

final class PlatformPresetTests: XCTestCase {
    func testEveryPresetIsValid() throws {
        let wide = try project(seconds: 20)
        let tall = try project(seconds: 20, width: 1080, height: 1920)
        XCTAssertEqual(Set(PlatformPreset.all.map(\.id)).count, PlatformPreset.all.count, "ids are unique")
        XCTAssertTrue(Set(PlatformPreset.all.map(\.id)).isDisjoint(with: ExportPreset.all.map(\.id)))
        for platform in SocialPlatform.allCases {
            XCTAssertFalse(PlatformPreset.presets(for: platform).isEmpty, platform.title)
        }
        for preset in PlatformPreset.all {
            let s = preset.settings
            XCTAssertTrue(s.codec.fitsMP4, preset.title)
            XCTAssertEqual(s.effectiveFileType, .mp4, preset.title)
            XCTAssertNotEqual(s.audio, .none, preset.title)
            XCTAssertNotEqual(s.frameRate, .project, preset.title)
            if case .custom(let mbps) = s.bitrate { XCTAssertTrue(ExportBitrate.mbpsRange.contains(mbps), preset.title) }
            for p in [wide, tall] {
                let r = try s.resolved(for: p)
                XCTAssertEqual(r.width % 2, 0); XCTAssertEqual(r.height % 2, 0)
                if let max = preset.maxFileBytes { XCTAssertLessThanOrEqual(r.estimatedFileSize, max, preset.title) }
            }
            if preset.shape == .vertical {
                let r = try s.resolved(for: wide)
                XCTAssertEqual([r.width, r.height], [1080, 1920], preset.title)
            }
            XCTAssertEqual(PlatformPreset.preset(preset.id), preset)
            XCTAssertEqual(preset.exportPreset.settings, s)
        }
    }

    func testYouTubeBitratesFollowItsGuide() {
        XCTAssertEqual(PlatformPreset.youTube1080p60.settings.bitrate, .custom(mbps: 15))
        XCTAssertEqual(PlatformPreset.youTube4K60.settings.codec, .hevc)
        XCTAssertEqual(PlatformPreset.youTube4K60.settings.resolution, .uhd4K)
    }

    func testWarnings() throws {
        let long = try project(seconds: 200)
        let shorts = PlatformPreset.youTubeShorts.warnings(for: long)
        XCTAssertTrue(shorts.contains(.tooLong(platform: .youTubeShorts, length: s(200), max: s(180))))
        // A wide project exported tall is laid out again.
        XCTAssertTrue(shorts.contains { if case .reframed = $0 { return true }; return false })
        XCTAssertTrue(shorts.contains { $0.isBlocking })
        // In to out within the limit: fine for length.
        var part = PlatformPreset.youTubeShorts.settings
        part.range = .range(TimeRange(start: s(20), duration: s(59)))
        XCTAssertFalse(PlatformPreset.youTubeShorts.warnings(for: long, settings: part).contains { $0.isBlocking })

        let tall = try project(seconds: 2, width: 1080, height: 1920)
        let reels = PlatformPreset.instagramReels.warnings(for: tall)
        XCTAssertEqual(reels, [.tooShort(platform: .instagramReels, length: s(2), min: s(3))])
        XCTAssertFalse(reels[0].isBlocking)
        XCTAssertEqual(PlatformPreset.youTube1080p30.warnings(for: tall), [.notLandscape(platform: .youTube)])

        let tenMinutes = try project(seconds: 600)
        let discord = PlatformPreset.discord10.warnings(for: tenMinutes)
        XCTAssertEqual(discord.count, 1)
        guard case .sizeTargetTooSmall = discord[0] else { return XCTFail("\(discord)") }
        let three = try project(seconds: 180)
        XCTAssertEqual(PlatformPreset.discord10.warnings(for: three),
                       [.resolutionLowered(width: 640, height: 360, target: 10_000_000)])

        // A preset without a target that would be too large for the site.
        var big = PlatformPreset.twitchClip
        big.maxFileBytes = 1_000_000
        XCTAssertTrue(big.warnings(for: try project(seconds: 30)).contains {
            if case .fileTooLarge = $0 { return true }; return false
        })
        for warning in shorts + reels + discord { XCTAssertFalse(warning.message.isEmpty) }
        XCTAssertEqual(PlatformWarning.clock(s(140)), "2:20")
        XCTAssertEqual(PlatformWarning.clock(s(3725)), "1:02:05")
    }

    func testEmptyRangeWarns() throws {
        let p = try project(seconds: 10)
        var settings = PlatformPreset.tikTok.settings
        settings.range = .range(TimeRange(start: s(20), duration: s(5)))
        XCTAssertEqual(PlatformPreset.tikTok.warnings(for: p, settings: settings), [.emptyRange])
    }
}

final class SafeZoneTests: XCTestCase {
    func testRectMaths() {
        let a = NormalizedRect(x: 0, y: 0, width: 0.5, height: 0.5)
        let b = NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        XCTAssertEqual(a.intersection(b), NormalizedRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25))
        XCTAssertEqual(a.coveredFraction(by: b), 0.25, accuracy: 1e-12)
        XCTAssertNil(a.intersection(NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1)), "touching edges don't overlap")
        XCTAssertEqual(a.union(b), NormalizedRect(x: 0, y: 0, width: 0.75, height: 0.75))
        XCTAssertTrue(NormalizedRect.full.contains(b))
        XCTAssertFalse(b.contains(a))
        XCTAssertEqual(SafeZones.titleSafeArea, NormalizedRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9))
        XCTAssertEqual(SafeZones.actionSafeArea.width, 0.93, accuracy: 1e-12)
    }

    func testZonesPerPlatform() {
        for platform in SocialPlatform.allCases {
            let zones = SafeZones.zones(for: platform)
            XCTAssertEqual(zones.covered.isEmpty, !platform.isVertical, platform.title)
            for area in zones.covered {
                XCTAssertTrue(NormalizedRect.full.contains(area.rect), "\(platform) \(area.id)")
                XCTAssertFalse(area.rect.isEmpty)
            }
            if platform.isVertical {
                let clear = zones.clearArea!
                XCTAssertGreaterThan(clear.area, 0.3, "room is left for the picture")
                for area in zones.covered { XCTAssertNil(clear.intersection(area.rect), "\(platform) \(area.id)") }
            }
        }
        // A wide export on a tall site: no overlays (the site shows it differently).
        XCTAssertTrue(SafeZones.zones(for: .tikTok, width: 1920, height: 1080).covered.isEmpty)
    }

    func testCheck() {
        let id = UUID()
        let zones = SafeZones.zones(for: .tikTok)
        // In the middle: fine.
        let middle = SafeZoneItem(clipID: id, name: "Hi", rect: NormalizedRect(x: 0.3, y: 0.45, width: 0.4, height: 0.05))
        XCTAssertTrue(zones.check([middle]).isEmpty)
        // Low captions run under the name and caption.
        let low = SafeZoneItem(clipID: id, name: "", rect: NormalizedRect(x: 0.2, y: 0.85, width: 0.6, height: 0.06),
                               isCaption: true)
        let warnings = zones.check([low])
        XCTAssertEqual(warnings.count, 1)
        guard case .covered(let platform, let areas) = warnings[0].kind else { return XCTFail() }
        XCTAssertEqual(platform, .tikTok)
        XCTAssertEqual(areas.map(\.id), ["bottom"])
        XCTAssertTrue(warnings[0].message.hasPrefix("Captions"))
        // Right side: the buttons.
        let side = SafeZoneItem(clipID: id, name: "Score", rect: NormalizedRect(x: 0.6, y: 0.5, width: 0.35, height: 0.05))
        XCTAssertEqual(zones.check([side]).first.map { w -> [String] in
            if case .covered(_, let a) = w.kind { return a.map(\.id) }; return []
        }, ["buttons"])
        // A hair over the edge of a zone is tolerated.
        let hair = SafeZoneItem(clipID: id, name: "x", rect: NormalizedRect(x: 0.3, y: 0.7, width: 0.4, height: 0.081))
        XCTAssertTrue(zones.check([hair]).isEmpty)
        // Without a site: near the edge is outside the title-safe area.
        let edge = SafeZoneItem(clipID: id, name: "Edge", rect: NormalizedRect(x: 0.01, y: 0.4, width: 0.5, height: 0.1))
        XCTAssertEqual(SafeZones.standard.check([edge]).map(\.kind), [.outsideTitleSafe])
        XCTAssertTrue(SafeZones.standard.check([middle]).isEmpty)
    }

    func testTitlePlacementEstimate() throws {
        var p = Project(name: "Tall", settings: ProjectSettings(width: 1080, height: 1920, frameRate: .fps30))
        let v1 = p.tracks[0].id
        // One short line in the middle.
        let title = TitleContent(text: "GG", size: 0.05)
        let clip = try p.insertTitle(title, inTrack: v1, at: .zero, duration: s(3))
        var items = p.textItems()
        XCTAssertEqual(items.count, 1)
        let r = items[0].rect
        XCTAssertEqual(r.x + r.width / 2, 0.5, accuracy: 1e-9)
        XCTAssertEqual(r.y + r.height / 2, 0.5, accuracy: 1e-9)
        XCTAssertEqual(r.height, 0.05 * 1.2, accuracy: 1e-9)
        XCTAssertEqual(r.width, 2 * 0.55 * 0.05 * 1920 / 1080, accuracy: 1e-9)
        XCTAssertTrue(p.safeZoneWarnings(for: .tikTok).isEmpty)

        // Moved down by 0.38 frame heights (where captions go): under TikTok's caption area.
        let i = p.tracks[0].clips.firstIndex { $0.id == clip.id }!
        p.tracks[0].clips[i].transform.y = 0.38
        let tall = ExportSettings(resolution: .project)
        XCTAssertEqual(p.safeZoneWarnings(for: .tikTok, settings: tall).count, 1)
        XCTAssertEqual(p.safeZoneWarnings(for: .instagramReels, settings: tall).count, 1)
        // On YouTube nothing covers it, and it is inside the title-safe area.
        XCTAssertTrue(p.safeZoneWarnings(for: .youTube, settings: tall).isEmpty)
        // Scale grows it about the frame's centre, so its offset grows too.
        p.tracks[0].clips[i].transform = ClipTransform(x: 0, y: 0.1, scale: 2)
        items = p.textItems()
        XCTAssertEqual(items[0].rect.y + items[0].rect.height / 2, 0.6, accuracy: 1e-9)
        XCTAssertEqual(items[0].rect.height, 0.05 * 1.2 * 2, accuracy: 1e-9)
        // A quarter turn swaps width and height (in pixels).
        p.tracks[0].clips[i].transform = ClipTransform(rotation: 90)
        let turned = p.textItems()[0].rect
        XCTAssertEqual(turned.width * 1080, r.height * 1920, accuracy: 1e-6)
        XCTAssertEqual(turned.height * 1920, r.width * 1080, accuracy: 1e-6)

        // Long text wraps inside 88% of the width.
        p.tracks[0].clips[i].transform = .identity
        p.tracks[0].clips[i].title?.text = String(repeating: "word ", count: 40)
        let wrapped = p.textItems()[0].rect
        XCTAssertLessThanOrEqual(wrapped.width, 0.88 + 1e-9)
        XCTAssertGreaterThan(wrapped.height, 0.06 * 3)

        // Outside the range, hidden tracks and empty text don't count.
        XCTAssertTrue(p.textItems(in: TimeRange(start: s(5), duration: s(1))).isEmpty)
        p.tracks[0].hidden = true
        XCTAssertTrue(p.textItems().isEmpty)
    }
}

final class ExportQueueTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ title: String, seconds: Double = 10) -> ExportQueueItem {
        ExportQueueItem(projectID: UUID(), projectName: "P", title: title, settings: ExportSettings(),
                        duration: s(seconds), added: date)
    }

    func testRunsInOrderOneAtATime() {
        var q = ExportQueue()
        let a = item("A"), b = item("B"), c = item("C")
        q.add(a); q.add(b); q.add(c)
        XCTAssertEqual(q.next?.id, a.id)
        q.start(a.id)
        XCTAssertNil(q.next, "one at a time")
        XCTAssertEqual(q.running?.id, a.id)
        XCTAssertEqual(q.item(a.id)?.attempts, 1)
        q.setProgress(a.id, 0.5)
        q.finish(a.id, fileName: "A.mp4", at: date)
        XCTAssertEqual(q.item(a.id)?.status, .finished(fileName: "A.mp4"))
        XCTAssertEqual(q.next?.id, b.id)
        q.isPaused = true
        XCTAssertNil(q.next)
        q.isPaused = false
        q.cancel(b.id)
        XCTAssertEqual(q.next?.id, c.id)
        q.start(c.id); q.fail(c.id, message: "No room")
        XCTAssertEqual(q.item(c.id)?.status, .failed("No room"))
        XCTAssertNil(q.next)
        XCTAssertFalse(q.hasPending)
        q.retry(c.id)
        XCTAssertEqual(q.next?.id, c.id)
        XCTAssertEqual(q.items.map(\.title), ["A", "B", "C"], "a retry keeps its place")
    }

    func testOverallProgressIsWeightedAndPerBatch() {
        var q = ExportQueue()
        let short = item("short", seconds: 10), long = item("long", seconds: 30)
        q.add(short); q.add(long)
        XCTAssertEqual(q.overallProgress, 0)
        q.start(short.id); q.setProgress(short.id, 0.5)
        XCTAssertEqual(q.overallProgress, 5.0 / 40, accuracy: 1e-9)
        q.finish(short.id, fileName: "s.mp4")
        q.start(long.id); q.setProgress(long.id, 0.5)
        XCTAssertEqual(q.overallProgress, 25.0 / 40, accuracy: 1e-9)
        q.finish(long.id, fileName: "l.mp4")
        XCTAssertEqual(q.overallProgress, 1)
        // A new export after everything finished starts a new batch.
        let next = item("next")
        q.add(next)
        XCTAssertEqual(q.overallProgress, 0)
        XCTAssertEqual(q.currentBatch.map(\.id), [next.id])
        // Cancelled ones don't hold the bar back.
        let extra = item("extra"); q.add(extra); q.cancel(extra.id)
        XCTAssertEqual(q.currentBatch.map(\.id), [next.id])
        q.setProgress(next.id, 0.9)
        XCTAssertEqual(q.item(next.id)?.progress, 0, "progress only while running")
    }

    func testReorderAndRemove() {
        var q = ExportQueue()
        let items = ["A", "B", "C", "D"].map { item($0) }
        items.forEach { q.add($0) }
        q.move(fromOffsets: IndexSet([0]), toOffset: 3)
        XCTAssertEqual(q.items.map(\.title), ["B", "C", "A", "D"])
        q.move(fromOffsets: IndexSet([2, 3]), toOffset: 0)
        XCTAssertEqual(q.items.map(\.title), ["A", "D", "B", "C"])
        q.move(fromOffsets: IndexSet([9]), toOffset: 0)
        XCTAssertEqual(q.items.map(\.title), ["A", "D", "B", "C"])
        q.move(items[2].id, to: 0)
        XCTAssertEqual(q.items.map(\.title), ["C", "A", "D", "B"])
        q.start(items[2].id)
        XCTAssertFalse(q.remove(items[2].id), "a running export is stopped first")
        XCTAssertTrue(q.remove(items[0].id))
        q.cancel(items[2].id)
        XCTAssertEqual(q.item(items[2].id)?.status, .cancelled)
        q.removeDone()
        XCTAssertEqual(q.items.map(\.title), ["D", "B"])
    }

    func testInterruptedExportsStartAgainThenGiveUp() {
        var q = ExportQueue()
        let a = item("A"); q.add(a)
        for attempt in 1...ExportQueue.maxAttempts {
            q.start(a.id)
            q.setProgress(a.id, 0.7)
            XCTAssertEqual(q.item(a.id)?.attempts, attempt)
            q.interrupt(a.id)
            if attempt < ExportQueue.maxAttempts {
                XCTAssertEqual(q.item(a.id)?.status, .waiting)
                XCTAssertEqual(q.item(a.id)?.progress, 0, "it starts again from the beginning")
            }
        }
        guard case .failed(let message)? = q.item(a.id)?.status else { return XCTFail() }
        XCTAssertTrue(message.contains("3 times"))
    }

    func testRecoverAfterLaunch() throws {
        var q = ExportQueue()
        let a = item("A"), b = item("B")
        q.add(a); q.add(b)
        q.start(a.id); q.setProgress(a.id, 0.4)
        // The app was ended: saved and read back with A still marked running.
        var read = try ExportQueue.decode(ExportQueue.encode(q))
        XCTAssertEqual(read.running?.id, a.id)
        XCTAssertEqual(read.recoverAfterLaunch(), 1)
        XCTAssertEqual(read.next?.id, a.id)
        XCTAssertEqual(read.item(a.id)?.attempts, 1)
    }

    func testSecondPass() {
        var q = ExportQueue()
        var a = item("Discord"); a.settings = PlatformPreset.discord10.settings
        let b = item("Other")
        q.add(a); q.add(b)
        q.start(a.id)
        XCTAssertFalse(q.needsSecondPass(a.id, actualBytes: 9_000_000), "it fits")
        XCTAssertTrue(q.needsSecondPass(a.id, actualBytes: 10_500_000))
        XCTAssertEqual(q.next?.id, a.id, "the second pass runs before the next export")
        XCTAssertEqual(q.item(a.id)?.pass, 2)
        XCTAssertLessThan(q.item(a.id)!.settings.sizeTarget!.correction, 1)
        q.start(a.id)
        XCTAssertFalse(q.needsSecondPass(a.id, actualBytes: 10_100_000), "only one more pass")
        // Without a target there is no second pass.
        q.finish(a.id, fileName: "a.mp4")
        q.start(b.id)
        XCTAssertFalse(q.needsSecondPass(b.id, actualBytes: .max))
    }

    func testPersistence() throws {
        var p = try project(seconds: 12)
        p.name = "Montage"
        var settings = PlatformPreset.tikTok.settings
        settings.range = .range(TimeRange(start: s(2), duration: s(5)))
        let queued = try ExportQueueItem(project: p, settings: settings, title: "TikTok", presetID: "tiktok", added: date)
        XCTAssertEqual(queued.duration, s(5))
        XCTAssertEqual(queued.snapshot, p)
        XCTAssertEqual(queued.projectName, "Montage")
        var q = ExportQueue()
        q.add(queued)
        q.add(item("Second"))
        q.start(queued.id)
        q.finish(queued.id, fileName: "Montage.mp4", at: date)
        q.isPaused = true
        let data = try ExportQueue.encode(q)
        let back = try ExportQueue.decode(data)
        XCTAssertEqual(back, q)
        XCTAssertEqual(back.item(queued.id)?.snapshot, p)
        XCTAssertEqual(back.item(queued.id)?.settings.range, settings.range)
        // A batch number carries on after reading.
        var more = back
        more.add(item("Third"))
        XCTAssertEqual(more.items.last?.batch, q.items.last?.batch, "still pending: the same batch")

        // A queue from a newer app is refused, not misread.
        var newer = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        newer["format"] = ExportQueue.currentFormat + 1
        XCTAssertThrowsError(try ExportQueue.decode(JSONSerialization.data(withJSONObject: newer)))
        // A minimal file reads with defaults.
        XCTAssertEqual(try ExportQueue.decode(Data("{}".utf8)), ExportQueue())
    }

    func testNothingUnexportableIsQueued() throws {
        let p = try project(seconds: 600)
        XCTAssertThrowsError(try ExportQueueItem(project: p, settings: PlatformPreset.discord10.settings, title: "D"))
        let empty = Project(name: "Empty")
        XCTAssertThrowsError(try ExportQueueItem(project: empty, settings: ExportSettings(), title: "E"))
    }
}
