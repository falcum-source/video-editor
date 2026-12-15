import XCTest
@testable import EditorCore

final class ExportSettingsTests: XCTestCase {
    private func size(_ r: ExportResolution, _ w: Int, _ h: Int) -> [Int] {
        let s = r.size(projectWidth: w, projectHeight: h)
        return [s.width, s.height]
    }

    func testNamedSizesKeepTheShape() {
        XCTAssertEqual(size(.uhd4K, 1920, 1080), [3840, 2160])
        XCTAssertEqual(size(.fullHD1080, 3840, 2160), [1920, 1080])
        XCTAssertEqual(size(.hd720, 1920, 1080), [1280, 720])
        XCTAssertEqual(size(.qhd1440, 1920, 1080), [2560, 1440])
        // Vertical projects turn the box.
        XCTAssertEqual(size(.fullHD1080, 1080, 1920), [1080, 1920])
        XCTAssertEqual(size(.uhd4K, 720, 1280), [2160, 3840])
        // Square: the short side of the box.
        XCTAssertEqual(size(.fullHD1080, 2000, 2000), [1080, 1080])
        // Wider than 16:9: limited by the width.
        XCTAssertEqual(size(.fullHD1080, 1920, 804), [1920, 804])
        // 4:3: limited by the height.
        XCTAssertEqual(size(.fullHD1080, 640, 480), [1440, 1080])
        XCTAssertEqual(size(.project, 1280, 720), [1280, 720])
    }

    func testSizesAreEvenAndInRange() {
        // 1920 × 1081 at 720p would be 1278.8 × 720.
        let odd = size(.hd720, 1919, 1081)
        XCTAssertEqual(odd[0] % 2, 0); XCTAssertEqual(odd[1] % 2, 0)
        XCTAssertEqual(size(.project, 1921, 1079), [1922, 1080])
        XCTAssertEqual(size(.custom(width: 1, height: 1), 100, 100), [16, 16])
        XCTAssertEqual(size(.custom(width: 20000, height: 9000), 100, 100), [8192, 8192])
        // Zero or bad project sizes don't crash.
        XCTAssertEqual(size(.fullHD1080, 0, 0), [1080, 1080])
    }

    func testCustomSizes() {
        XCTAssertEqual(size(.custom(width: 1080, height: 1920), 1920, 1080), [1080, 1920])
        // One side 0: the project's shape.
        XCTAssertEqual(size(.custom(width: 1000, height: 0), 1920, 1080), [1000, 562])
        XCTAssertEqual(size(.custom(width: 0, height: 1280), 1080, 1920), [720, 1280])
        XCTAssertEqual(size(.custom(width: 0, height: 0), 1920, 1080), [1920, 1080])
    }

    func testFrameRates() {
        XCTAssertEqual(ExportFrameRate.project.rate(project: .ntsc30), .ntsc30)
        XCTAssertEqual(ExportFrameRate.fps60.rate(project: .ntsc30), .fps60)
        XCTAssertEqual(ExportFrameRate.fps25.rate(project: .fps24), .fps25)
        XCTAssertEqual(ExportFrameRate.allCases.count, 6)
    }

    func testAutoBitrate() {
        let hd = ExportSettings.videoBitsPerSecond(codec: .h264, bitrate: .auto(.high), width: 1920, height: 1080, fps: 60)
        XCTAssertEqual(hd, Int(1920.0 * 1080 * 60 * 0.1))
        // Close to YouTube's 12 Mbit/s for 1080p60.
        XCTAssertTrue((11_000_000...14_000_000).contains(hd))
        let hevc = ExportSettings.videoBitsPerSecond(codec: .hevc, bitrate: .auto(.high), width: 1920, height: 1080, fps: 60)
        XCTAssertLessThan(hevc, hd)
        let low = ExportSettings.videoBitsPerSecond(codec: .h264, bitrate: .auto(.low), width: 1920, height: 1080, fps: 60)
        let best = ExportSettings.videoBitsPerSecond(codec: .h264, bitrate: .auto(.best), width: 1920, height: 1080, fps: 60)
        XCTAssertLessThan(low, hd); XCTAssertGreaterThan(best, hd)
        // Twice the pixels per second, twice the bits.
        let hd30 = ExportSettings.videoBitsPerSecond(codec: .h264, bitrate: .auto(.high), width: 1920, height: 1080, fps: 30)
        XCTAssertEqual(Double(hd) / Double(hd30), 2, accuracy: 0.001)
        // Tiny pictures still get a usable minimum.
        XCTAssertEqual(ExportSettings.videoBitsPerSecond(codec: .hevc, bitrate: .auto(.low), width: 16, height: 16, fps: 24),
                       1_000_000)
    }

    func testCustomBitrateIsClamped() {
        func bits(_ mbps: Double) -> Int {
            ExportSettings.videoBitsPerSecond(codec: .h264, bitrate: .custom(mbps: mbps), width: 1920, height: 1080, fps: 30)
        }
        XCTAssertEqual(bits(20), 20_000_000)
        XCTAssertEqual(bits(0), 500_000)
        XCTAssertEqual(bits(10_000), 500_000_000)
        XCTAssertEqual(bits(.nan), 10_000_000)
    }

    func testProResIgnoresTheBitrateChoice() {
        let a = ExportSettings.videoBitsPerSecond(codec: .proRes422HQ, bitrate: .custom(mbps: 5), width: 1920, height: 1080,
                                                  fps: 30000.0 / 1001)
        XCTAssertEqual(a, 220_000_000)
        let b = ExportSettings.videoBitsPerSecond(codec: .proRes422, bitrate: .auto(.low), width: 3840, height: 2160,
                                                  fps: 30000.0 / 1001)
        XCTAssertEqual(b, 147_000_000 * 4)
    }

    func testResolvedSettings() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings = ProjectSettings(width: 1920, height: 1080, frameRate: .fps30)
        try p.append(media: video, toTrack: v1)
        let r = try ExportPreset.youTube1080p60.settings.resolved(for: p)
        XCTAssertEqual(r.width, 1920); XCTAssertEqual(r.height, 1080)
        XCTAssertEqual(r.frameRate, .fps60)
        XCTAssertEqual(r.keyframeIntervalFrames, 30)
        XCTAssertEqual(r.keyframeIntervalSeconds, 0.5)
        XCTAssertEqual(r.range, TimeRange(start: .zero, duration: s(10)))
        XCTAssertEqual(r.fileType, .mp4); XCTAssertEqual(r.fileExtension, "mp4")
        XCTAssertEqual(r.audio, .aac(.kbps256))

        let master = try ExportPreset.proResMaster.settings.resolved(for: p)
        XCTAssertEqual(master.fileType, .mov)
        XCTAssertNil(master.keyframeIntervalFrames)
        XCTAssertEqual(master.frameRate, .fps30)

        var zero = ExportSettings(); zero.keyframeInterval = 0
        XCTAssertNil(try zero.resolved(for: p).keyframeIntervalFrames)
    }

    func testFileTypeFollowsTheCodec() {
        var s = ExportSettings(codec: .proRes422, fileType: .mp4)
        XCTAssertEqual(s.effectiveFileType, .mov)
        s.codec = .hevcAlpha
        XCTAssertEqual(s.effectiveFileType, .mov)
        s.codec = .hevc
        XCTAssertEqual(s.effectiveFileType, .mp4)
        s.audio = .pcm
        XCTAssertEqual(s.effectiveFileType, .mov)
        s.audio = .none; s.fileType = .mov
        XCTAssertEqual(s.effectiveFileType, .mov)
    }

    func testH264TooLargeIsRefused() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1)
        let s = ExportSettings(codec: .h264, resolution: .custom(width: 7680, height: 4320))
        XCTAssertThrowsError(try s.resolved(for: p)) { error in
            XCTAssertEqual(error as? ExportSettingsError, .tooLarge(codec: .h264, width: 7680, height: 4320))
            XCTAssertNotNil((error as? LocalizedError)?.errorDescription)
        }
        var hevc = s; hevc.codec = .hevc
        XCTAssertNoThrow(try hevc.resolved(for: p))
        // Vertical 4K fits H.264 either way round.
        let tall = ExportSettings(codec: .h264, resolution: .custom(width: 2160, height: 3840))
        XCTAssertNoThrow(try tall.resolved(for: p))
    }

    func testRanges() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings = ProjectSettings(width: 1920, height: 1080, frameRate: .fps30)
        let first = try p.append(media: video, toTrack: v1)
        let second = try p.append(media: video, toTrack: v1)
        XCTAssertEqual(ExportRange.whole.resolve(in: p), TimeRange(start: .zero, duration: s(20)))
        XCTAssertEqual(ExportRange.clip(second.id).resolve(in: p), second.range)
        XCTAssertEqual(ExportRange.clip(first.id).resolve(in: p), TimeRange(start: .zero, duration: s(10)))
        XCTAssertNil(ExportRange.clip(UUID()).resolve(in: p))
        // Snapped out to whole frames and kept inside the timeline.
        let r = ExportRange.range(TimeRange(start: Time(seconds: 1.01), end: Time(seconds: 25))).resolve(in: p)!
        XCTAssertEqual(r.start, FrameRate.fps30.time(ofFrame: 30))
        XCTAssertEqual(r.end, s(20))
        XCTAssertNil(ExportRange.range(TimeRange(start: s(21), duration: s(2))).resolve(in: p))
        XCTAssertNil(ExportRange.range(TimeRange(start: s(3), duration: .zero)).resolve(in: p))
        XCTAssertNil(ExportRange.range(TimeRange(start: s(-5), duration: s(1))).resolve(in: p))
        let empty = Project(name: "Empty")
        XCTAssertNil(ExportRange.whole.resolve(in: empty))
        XCTAssertThrowsError(try ExportSettings().resolved(for: empty)) {
            XCTAssertEqual($0 as? ExportSettingsError, .emptyRange)
        }
        XCTAssertThrowsError(try AudioExportSettings().resolvedRange(for: empty))
    }

    func testNTSCRange() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings = ProjectSettings(width: 1920, height: 1080, frameRate: .ntsc30)
        try p.append(media: video, toTrack: v1)
        let r = ExportRange.range(TimeRange(start: s(2), end: s(4))).resolve(in: p)!
        XCTAssertEqual(r.start, FrameRate.ntsc30.floor(s(2)))
        XCTAssertEqual(r.end, FrameRate.ntsc30.ceil(s(4)))
        XCTAssertEqual(ExportFrameRate.project.rate(project: p.settings.frameRate), .ntsc30)
    }

    func testEstimatedFileSize() throws {
        let settings = ExportSettings(codec: .h264, resolution: .fullHD1080, frameRate: .fps30,
                                      bitrate: .custom(mbps: 8), audio: .aac(.kbps128))
        let project = ProjectSettings(width: 3840, height: 2160, frameRate: .fps60)
        // (8 Mbit/s + 128 kbit/s) × 60 s / 8 ≈ 61 MB, plus 1%.
        let bytes = settings.estimatedFileSize(duration: s(60), project: project)
        XCTAssertEqual(bytes, Int64((8_128_000.0 * 60 / 8 * 1.01).rounded()))
        XCTAssertEqual(settings.estimatedFileSize(duration: .zero, project: project), 0)
        XCTAssertEqual(settings.estimatedFileSize(duration: s(-3), project: project), 0)

        var (p, video, _, _, v1, _) = makeProject()
        p.settings = project
        try p.append(media: video, toTrack: v1)
        let resolved = try settings.resolved(for: p)
        XCTAssertEqual(resolved.estimatedFileSize, settings.estimatedFileSize(duration: s(10), project: project))
        XCTAssertEqual(resolved.estimatedFileSize(duration: s(60)), bytes)

        let silent = ExportSettings(codec: .h264, resolution: .fullHD1080, frameRate: .fps30, bitrate: .custom(mbps: 8),
                                    audio: .none)
        XCTAssertLessThan(silent.estimatedFileSize(duration: s(60), project: project), bytes)
    }

    func testPresets() throws {
        XCTAssertEqual(ExportPreset.all.count, 6)
        XCTAssertEqual(Set(ExportPreset.all.map(\.id)).count, 6)
        XCTAssertEqual(ExportPreset.all.map(\.title), ["YouTube 4K60", "YouTube 1080p60",
                                                      "TikTok / Reels / Shorts 1080×1920", "Instagram square",
                                                      "ProRes master", "Small file"])
        var (p, video, _, _, v1, _) = makeProject()
        p.settings = ProjectSettings(width: 1920, height: 1080, frameRate: .fps30)
        try p.append(media: video, toTrack: v1)
        let sizes = try ExportPreset.all.map { try $0.settings.resolved(for: p) }.map { [$0.width, $0.height] }
        XCTAssertEqual(sizes, [[3840, 2160], [1920, 1080], [1080, 1920], [1080, 1080], [1920, 1080], [1280, 720]])
        let small = try ExportPreset.smallFile.settings.resolved(for: p)
        let big = try ExportPreset.youTube4K60.settings.resolved(for: p)
        XCTAssertLessThan(small.estimatedFileSize, big.estimatedFileSize)
    }

    func testAudioOnly() {
        let wav = AudioExportSettings(format: .wav)
        XCTAssertEqual(wav.format.fileExtension, "wav")
        // 48 kHz × 2 channels × 3 bytes = 288 000 bytes a second.
        XCTAssertEqual(wav.estimatedFileSize(duration: s(10)), Int64((2_880_000 * 1.01).rounded()))
        let m4a = AudioExportSettings(format: .m4a(.kbps320))
        XCTAssertEqual(m4a.format.fileExtension, "m4a")
        XCTAssertEqual(m4a.estimatedFileSize(duration: s(8)), Int64((320_000.0 * 8 / 8 * 1.01).rounded()))
        XCTAssertEqual(AACBitrate.allCases.map(\.rawValue), [128, 192, 256, 320])
    }

    func testSettingsSaveAndLoad() throws {
        for preset in ExportPreset.all {
            var settings = preset.settings
            settings.range = .range(TimeRange(start: s(1), duration: s(2)))
            let back = try JSONDecoder().decode(ExportSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(back, settings)
        }
        let clip = ExportSettings(range: .clip(UUID()))
        XCTAssertEqual(try JSONDecoder().decode(ExportSettings.self, from: JSONEncoder().encode(clip)), clip)
        let audio = AudioExportSettings(format: .wav, range: .whole)
        XCTAssertEqual(try JSONDecoder().decode(AudioExportSettings.self, from: JSONEncoder().encode(audio)), audio)
    }
}
