import Foundation

// What an export makes: codec, size, frame rate, bitrate, sound, the part of the timeline and the file type. Plain
// values; the engine turns a `ResolvedExport` into AVAssetWriter settings. The picture is SDR (Rec. 709) or HDR
// (BT.2020 HLG or PQ, 10-bit HEVC or ProRes): by default what the project is (`ExportDynamicRange`, HDR.swift).

/// The picture's compression.
public enum ExportCodec: String, Codable, CaseIterable, Sendable, Identifiable {
    case h264, hevc
    /// HEVC with a transparency channel. The timeline is drawn over black, so the channel would be opaque: the
    /// engine doesn't offer it until the compositor can draw transparent frames.
    case hevcAlpha
    /// Apple ProRes 422 / 422 HQ: very large files for further editing. Only devices with a ProRes encoder
    /// (the engine checks) and only in .mov.
    case proRes422, proRes422HQ

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC (H.265)"
        case .hevcAlpha: return "HEVC with transparency"
        case .proRes422: return "Apple ProRes 422"
        case .proRes422HQ: return "Apple ProRes 422 HQ"
        }
    }

    public var isProRes: Bool { self == .proRes422 || self == .proRes422HQ }
    /// Whether it can carry HDR (10 bits): HEVC (Main10) and ProRes. H.264 files are always SDR.
    public var supportsHDR: Bool {
        switch self {
        case .hevc, .proRes422, .proRes422HQ: return true
        case .h264, .hevcAlpha: return false
        }
    }

    /// ProRes has fixed data rates: no bitrate or keyframe choice.
    public var hasBitrate: Bool { !isProRes }
    /// Only these can go in an .mp4 (the others need .mov).
    public var fitsMP4: Bool { self == .h264 || self == .hevc }
    /// The largest picture the iPhone and iPad hardware encoders take (width × height, either way round).
    public var maxSize: (long: Int, short: Int) {
        switch self {
        case .h264: return (4096, 2304)
        default: return (8192, 4320)
        }
    }

    /// Bits per pixel per frame at `.high` quality; HEVC needs about 60% of H.264 for the same look.
    var bitsPerPixel: Double {
        switch self {
        case .h264: return 0.10
        case .hevc, .hevcAlpha: return 0.06
        case .proRes422, .proRes422HQ: return 0
        }
    }

    /// ProRes target data rate at 1920 × 1080, 29.97 fps (Apple's ProRes white paper), in bits per second.
    var proResReferenceRate: Double {
        switch self {
        case .proRes422: return 147_000_000
        case .proRes422HQ: return 220_000_000
        default: return 0
        }
    }
}

/// The picture size. The named sizes keep the project's shape (landscape, vertical or square) and fit inside their
/// box turned the project's way: 1080p is at most 1920 × 1080 for a wide project and 1080 × 1920 for a tall one.
public enum ExportResolution: Hashable, Codable, Sendable {
    case project
    case uhd4K, qhd1440, fullHD1080, hd720
    /// An exact size. Give 0 for one side to keep the project's shape. A shape other than the project's lays each
    /// clip out again in the new frame by its fit mode (as if the project had that size).
    case custom(width: Int, height: Int)

    public static let named: [ExportResolution] = [.project, .uhd4K, .qhd1440, .fullHD1080, .hd720]
    public static let minSide = 16, maxSide = 8192

    public var title: String {
        switch self {
        case .project: return "Project size"
        case .uhd4K: return "4K"
        case .qhd1440: return "1440p"
        case .fullHD1080: return "1080p"
        case .hd720: return "720p"
        case .custom(let w, let h): return "\(w) × \(h)"
        }
    }

    /// The box (long side, short side) a named size fits in.
    var box: (long: Int, short: Int)? {
        switch self {
        case .uhd4K: return (3840, 2160)
        case .qhd1440: return (2560, 1440)
        case .fullHD1080: return (1920, 1080)
        case .hd720: return (1280, 720)
        case .project, .custom: return nil
        }
    }

    /// The frame size for a project of this size: even numbers (encoders need them), within 16…8192.
    public func size(projectWidth: Int, projectHeight: Int) -> (width: Int, height: Int) {
        let pw = Double(max(1, projectWidth)), ph = Double(max(1, projectHeight))
        let w: Double, h: Double
        switch self {
        case .project:
            w = pw; h = ph
        case .custom(let cw, let ch):
            if cw > 0, ch > 0 { w = Double(cw); h = Double(ch) }
            else if cw > 0 { w = Double(cw); h = Double(cw) * ph / pw }
            else if ch > 0 { h = Double(ch); w = Double(ch) * pw / ph }
            else { w = pw; h = ph }
        case .uhd4K, .qhd1440, .fullHD1080, .hd720:
            let box = self.box!
            let (bw, bh) = pw >= ph ? (Double(box.long), Double(box.short)) : (Double(box.short), Double(box.long))
            let scale = min(bw / pw, bh / ph)
            w = pw * scale; h = ph * scale
        }
        return (ExportResolution.even(w), ExportResolution.even(h))
    }

    static func even(_ value: Double) -> Int {
        let v = Int((value / 2).rounded()) * 2
        return min(max(v, minSide), maxSide)
    }
}

public enum ExportFrameRate: String, Hashable, Codable, CaseIterable, Sendable, Identifiable {
    case project, fps24, fps25, fps30, fps50, fps60

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .project: return "Project rate"
        case .fps24: return "24 fps"
        case .fps25: return "25 fps"
        case .fps30: return "30 fps"
        case .fps50: return "50 fps"
        case .fps60: return "60 fps"
        }
    }

    public func rate(project: FrameRate) -> FrameRate {
        switch self {
        case .project: return project
        case .fps24: return .fps24
        case .fps25: return .fps25
        case .fps30: return .fps30
        case .fps50: return .fps50
        case .fps60: return .fps60
        }
    }
}

/// How hard the automatic bitrate works.
public enum ExportQuality: String, Hashable, Codable, CaseIterable, Sendable, Identifiable {
    case low, medium, high, best

    public var id: String { rawValue }
    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    var factor: Double {
        switch self {
        case .low: return 0.5
        case .medium: return 0.75
        case .high: return 1
        case .best: return 1.5
        }
    }
}

public enum ExportBitrate: Hashable, Codable, Sendable {
    /// From the picture: width × height × frames per second × bits per pixel for the codec × the quality.
    case auto(ExportQuality)
    /// Megabits per second, kept within 0.5…500.
    case custom(mbps: Double)

    public static let mbpsRange: ClosedRange<Double> = 0.5...500
}

public enum AACBitrate: Int, Hashable, Codable, CaseIterable, Sendable, Identifiable {
    case kbps128 = 128, kbps192 = 192, kbps256 = 256, kbps320 = 320

    public var id: Int { rawValue }
    public var title: String { "\(rawValue) kbps" }
}

public enum ExportAudio: Hashable, Codable, Sendable {
    case none
    case aac(AACBitrate)
    /// Uncompressed 24-bit, 48 kHz stereo; .mov only (for masters).
    case pcm

    public var title: String {
        switch self {
        case .none: return "No sound"
        case .aac(let rate): return "AAC \(rate.title)"
        case .pcm: return "Uncompressed (PCM)"
        }
    }

    /// Bits per second (48 kHz stereo).
    public var bitsPerSecond: Int {
        switch self {
        case .none: return 0
        case .aac(let rate): return rate.rawValue * 1000
        case .pcm: return 48_000 * 2 * 24
        }
    }
}

/// Which part of the timeline. The model has no in and out marks yet: `.range` is for them (or any chosen stretch).
public enum ExportRange: Hashable, Codable, Sendable {
    case whole
    case range(TimeRange)
    case clip(UUID)

    /// The stretch to render, on the project's frames and inside the timeline; nil when it is empty or the clip is
    /// gone.
    public func resolve(in project: Project) -> TimeRange? {
        let rate = project.settings.frameRate
        let total = project.duration
        let wanted: TimeRange
        switch self {
        case .whole: wanted = TimeRange(start: .zero, duration: total)
        case .range(let r): wanted = r
        case .clip(let id):
            guard let clip = project.clip(id) else { return nil }
            wanted = clip.range
        }
        let start = rate.floor(wanted.start).clamped(.zero, total)
        // The end isn't snapped past the timeline's end (it may not be on a frame).
        let end = min(rate.ceil(wanted.end), total)
        guard end > start else { return nil }
        return TimeRange(start: start, end: end)
    }
}

public enum ExportFileType: String, Hashable, Codable, CaseIterable, Sendable, Identifiable {
    case mp4, mov

    public var id: String { rawValue }
    public var fileExtension: String { rawValue }
    public var title: String { self == .mp4 ? "MP4" : "QuickTime (MOV)" }
}

/// SDR or HDR in the file.
public enum ExportDynamicRange: String, Hashable, Codable, CaseIterable, Sendable, Identifiable {
    /// What the project is (`ProjectSettings.dynamicRange`); SDR when the codec can't carry HDR (H.264).
    case project
    /// SDR (Rec. 709), HDR clips brought down by their tone mapping: for anywhere that doesn't show HDR well.
    case sdr
    case hlg, pq

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .project: return "As the project"
        case .sdr: return ProjectDynamicRange.sdr.title
        case .hlg: return ProjectDynamicRange.hlg.title
        case .pq: return ProjectDynamicRange.pq.title
        }
    }

    /// What is written, for a project in `project` with `codec`. Throws `ExportSettingsError.hdrNeedsCodec` when HDR
    /// is asked for by name and the codec can't carry it.
    public func resolve(project: ProjectDynamicRange, codec: ExportCodec) throws -> ProjectDynamicRange {
        let wanted: ProjectDynamicRange
        switch self {
        case .project: wanted = project
        case .sdr: wanted = .sdr
        case .hlg: wanted = .hlg
        case .pq: wanted = .pq
        }
        guard wanted.isHDR, !codec.supportsHDR else { return wanted }
        if self == .project { return .sdr }
        throw ExportSettingsError.hdrNeedsCodec(codec)
    }
}

/// Why settings can't be exported, in words for the user.
public enum ExportSettingsError: Error, Equatable, Sendable, LocalizedError {
    case emptyRange
    case tooLarge(codec: ExportCodec, width: Int, height: Int)
    /// HDR asked for with a codec that is 8-bit only (H.264).
    case hdrNeedsCodec(ExportCodec)
    /// A target file size (`ExportSettings.sizeTarget`) too small for this length: `minimum` bytes would do.
    case targetSizeTooSmall(target: Int64, minimum: Int64)

    public var errorDescription: String? {
        switch self {
        case .emptyRange:
            return "The part of the timeline to export is empty."
        case .tooLarge(let codec, let w, let h):
            let max = codec.maxSize
            return "\(codec.title) can't make a \(w) × \(h) video (at most \(max.long) × \(max.short)). "
                + "Choose a smaller size or another codec."
        case .hdrNeedsCodec(let codec):
            return "\(codec.title) can't carry HDR. Choose HEVC or ProRes, or export in SDR."
        case .targetSizeTooSmall(let target, let minimum):
            return "\(ExportSettingsError.megabytes(target)) is too small for this length: it needs at least "
                + "\(ExportSettingsError.megabytes(minimum)). Export a shorter part, or choose a larger size."
        }
    }

    /// "9.5 MB" (decimal megabytes, one decimal under 100).
    static func megabytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_000_000
        return mb < 100 ? String(format: "%.1f MB", mb) : "\(Int(mb.rounded())) MB"
    }
}

public struct ExportSettings: Hashable, Codable, Sendable {
    public var codec: ExportCodec
    public var resolution: ExportResolution
    public var frameRate: ExportFrameRate
    public var bitrate: ExportBitrate
    /// Seconds between key frames (0: the encoder chooses). Ignored for ProRes, where every frame is one.
    public var keyframeInterval: Double
    public var audio: ExportAudio
    public var range: ExportRange
    public var fileType: ExportFileType
    /// Measure the mix first, then bring it to this loudness with a true-peak limiter at −1 dBTP; nil: as mixed.
    public var loudnessTarget: LoudnessTarget? = nil
    /// Captions tracks drawn into the picture (they are titles); false hides them in the export only.
    public var includeCaptions: Bool = true
    /// Also put the captions in the file as a soft subtitle track (tx3g / mov_text) that players can turn on and
    /// off. Only where the device's writer takes one (the engine checks); otherwise the file has none.
    public var embedSubtitles: Bool = false
    /// The track the soft subtitles come from; nil: the top captions track.
    public var subtitleTrackID: UUID? = nil
    /// Write the markers into the file as chapters (a chapter text track).
    public var embedChapters: Bool = false
    /// SDR or HDR in the file (`.project`: as the project, SDR with H.264).
    public var dynamicRange: ExportDynamicRange = .project
    /// At most this many bytes (Discord's 10 MB…): the bitrate comes from the length, the size may step down
    /// (ExportSizeTarget.swift). Ignored for ProRes, whose data rate is fixed. nil: the bitrate as set.
    public var sizeTarget: ExportSizeTarget? = nil

    public init(codec: ExportCodec = .h264, resolution: ExportResolution = .project,
                frameRate: ExportFrameRate = .project, bitrate: ExportBitrate = .auto(.high),
                keyframeInterval: Double = 2, audio: ExportAudio = .aac(.kbps256), range: ExportRange = .whole,
                fileType: ExportFileType = .mp4, loudnessTarget: LoudnessTarget? = nil, includeCaptions: Bool = true,
                embedSubtitles: Bool = false, subtitleTrackID: UUID? = nil, embedChapters: Bool = false,
                dynamicRange: ExportDynamicRange = .project, sizeTarget: ExportSizeTarget? = nil) {
        self.codec = codec; self.resolution = resolution; self.frameRate = frameRate; self.bitrate = bitrate
        self.keyframeInterval = keyframeInterval; self.audio = audio; self.range = range; self.fileType = fileType
        self.loudnessTarget = loudnessTarget; self.includeCaptions = includeCaptions
        self.embedSubtitles = embedSubtitles; self.subtitleTrackID = subtitleTrackID; self.embedChapters = embedChapters
        self.dynamicRange = dynamicRange; self.sizeTarget = sizeTarget
    }

    private enum CodingKeys: String, CodingKey {
        case codec, resolution, frameRate, bitrate, keyframeInterval, audio, range, fileType, loudnessTarget
        case includeCaptions, embedSubtitles, subtitleTrackID, embedChapters
        case dynamicRange, sizeTarget
    }

    // Settings saved before captions, subtitles and chapters were export options decode with their defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ExportSettings()
        codec = try c.decodeIfPresent(ExportCodec.self, forKey: .codec) ?? d.codec
        resolution = try c.decodeIfPresent(ExportResolution.self, forKey: .resolution) ?? d.resolution
        frameRate = try c.decodeIfPresent(ExportFrameRate.self, forKey: .frameRate) ?? d.frameRate
        bitrate = try c.decodeIfPresent(ExportBitrate.self, forKey: .bitrate) ?? d.bitrate
        keyframeInterval = try c.decodeIfPresent(Double.self, forKey: .keyframeInterval) ?? d.keyframeInterval
        audio = try c.decodeIfPresent(ExportAudio.self, forKey: .audio) ?? d.audio
        range = try c.decodeIfPresent(ExportRange.self, forKey: .range) ?? d.range
        fileType = try c.decodeIfPresent(ExportFileType.self, forKey: .fileType) ?? d.fileType
        loudnessTarget = try c.decodeIfPresent(LoudnessTarget.self, forKey: .loudnessTarget)
        includeCaptions = try c.decodeIfPresent(Bool.self, forKey: .includeCaptions) ?? true
        embedSubtitles = try c.decodeIfPresent(Bool.self, forKey: .embedSubtitles) ?? false
        subtitleTrackID = try c.decodeIfPresent(UUID.self, forKey: .subtitleTrackID)
        embedChapters = try c.decodeIfPresent(Bool.self, forKey: .embedChapters) ?? false
        dynamicRange = try c.decodeIfPresent(ExportDynamicRange.self, forKey: .dynamicRange) ?? .project
        sizeTarget = try c.decodeIfPresent(ExportSizeTarget.self, forKey: .sizeTarget)
    }

    /// The file type it will really be written as: .mov when the codec or the sound can't go in an .mp4.
    public var effectiveFileType: ExportFileType {
        if !codec.fitsMP4 { return .mov }
        if audio == .pcm { return .mov }
        return fileType
    }

    /// Everything worked out for one project. Throws `ExportSettingsError`.
    public func resolved(for project: Project) throws -> ResolvedExport {
        guard let range = range.resolve(in: project) else { throw ExportSettingsError.emptyRange }
        let size = resolution.size(projectWidth: project.settings.width, projectHeight: project.settings.height)
        let max = codec.maxSize
        if Swift.max(size.width, size.height) > max.long || Swift.min(size.width, size.height) > max.short {
            throw ExportSettingsError.tooLarge(codec: codec, width: size.width, height: size.height)
        }
        let pictureRange = try dynamicRange.resolve(project: project.settings.dynamicRange, codec: codec)
        let rate = frameRate.rate(project: project.settings.frameRate)
        let fps = rate.framesPerSecond
        var width = size.width, height = size.height, sound = audio
        var videoBits = ExportSettings.videoBitsPerSecond(codec: codec, bitrate: bitrate, width: width,
                                                          height: height, fps: fps, hdr: pictureRange.isHDR)
        if let sizeTarget, codec.hasBitrate {
            let plan = try sizeTarget.plan(codec: codec, width: width, height: height, fps: fps, audio: audio,
                                           duration: range.duration, normalVideoBitsPerSecond: videoBits)
            width = plan.width; height = plan.height; videoBits = plan.videoBitsPerSecond; sound = plan.audio
        }
        let keyFrames: Int? = codec.hasBitrate && keyframeInterval > 0
            ? Swift.max(1, Int((keyframeInterval * fps).rounded())) : nil
        return ResolvedExport(codec: codec, width: width, height: height, frameRate: rate,
                              videoBitsPerSecond: videoBits, keyframeIntervalFrames: keyFrames,
                              keyframeIntervalSeconds: keyFrames == nil ? nil : keyframeInterval,
                              audio: sound, range: range, fileType: effectiveFileType, dynamicRange: pictureRange)
    }

    /// How much more an automatic bitrate gives an HDR picture: 10 bits and highlights need about a quarter more.
    public static let hdrBitrateFactor = 1.25

    /// The picture's data rate in bits per second. `hdr`: an automatic bitrate is `hdrBitrateFactor` higher.
    public static func videoBitsPerSecond(codec: ExportCodec, bitrate: ExportBitrate, width: Int, height: Int,
                                          fps: Double, hdr: Bool = false) -> Int {
        let pixelsPerSecond = Double(width * height) * fps
        if codec.isProRes {
            return Int(codec.proResReferenceRate * pixelsPerSecond / (1920 * 1080 * 30000 / 1001))
        }
        switch bitrate {
        case .auto(let quality):
            // At least 1 Mbit/s: small pictures still need some.
            let more = hdr ? hdrBitrateFactor : 1
            return Swift.max(1_000_000, Int(pixelsPerSecond * codec.bitsPerPixel * quality.factor * more))
        case .custom(let mbps):
            let clamped = Swift.min(Swift.max(mbps.isFinite ? mbps : 10, ExportBitrate.mbpsRange.lowerBound),
                                    ExportBitrate.mbpsRange.upperBound)
            return Int(clamped * 1_000_000)
        }
    }

    /// About how many bytes the file takes for this long, for a project of this size.
    public func estimatedFileSize(duration: Time, project: ProjectSettings) -> Int64 {
        let size = resolution.size(projectWidth: project.width, projectHeight: project.height)
        let fps = frameRate.rate(project: project.frameRate).framesPerSecond
        let hdr = (try? dynamicRange.resolve(project: project.dynamicRange, codec: codec))?.isHDR ?? false
        let video = ExportSettings.videoBitsPerSecond(codec: codec, bitrate: bitrate, width: size.width,
                                                      height: size.height, fps: fps, hdr: hdr)
        if let sizeTarget, codec.hasBitrate {
            // Too small a target: the file can't be made, but the estimate is what it would at least take.
            guard let plan = try? sizeTarget.plan(codec: codec, width: size.width, height: size.height, fps: fps,
                                                  audio: audio, duration: duration, normalVideoBitsPerSecond: video)
            else { return sizeTarget.minimumBytes(audio: audio, duration: duration) }
            return plan.estimatedBytes
        }
        return ExportSettings.bytes(bitsPerSecond: video + audio.bitsPerSecond, duration: duration)
    }

    /// Bits per second over a duration, plus about 1% for the container.
    static func bytes(bitsPerSecond: Int, duration: Time) -> Int64 {
        Int64((Double(bitsPerSecond) * Swift.max(0, duration.seconds) / 8 * 1.01).rounded())
    }
}

/// Settings worked out for one project: what the engine writes.
public struct ResolvedExport: Hashable, Sendable {
    public var codec: ExportCodec
    public var width: Int
    public var height: Int
    public var frameRate: FrameRate
    public var videoBitsPerSecond: Int
    /// nil: the encoder chooses (or ProRes, all key frames).
    public var keyframeIntervalFrames: Int?
    public var keyframeIntervalSeconds: Double?
    public var audio: ExportAudio
    public var range: TimeRange
    public var fileType: ExportFileType
    /// What the picture is written in: SDR, or HDR (HEVC Main10 / ProRes tagged BT.2020 HLG or PQ).
    public var dynamicRange: ProjectDynamicRange

    public init(codec: ExportCodec, width: Int, height: Int, frameRate: FrameRate, videoBitsPerSecond: Int,
                keyframeIntervalFrames: Int?, keyframeIntervalSeconds: Double?, audio: ExportAudio, range: TimeRange,
                fileType: ExportFileType, dynamicRange: ProjectDynamicRange = .sdr) {
        self.codec = codec; self.width = width; self.height = height; self.frameRate = frameRate
        self.videoBitsPerSecond = videoBitsPerSecond; self.keyframeIntervalFrames = keyframeIntervalFrames
        self.keyframeIntervalSeconds = keyframeIntervalSeconds; self.audio = audio; self.range = range
        self.fileType = fileType; self.dynamicRange = dynamicRange
    }

    /// How the compositor draws this export of a project.
    public func colorPipeline(for project: Project) -> ColorPipeline { project.colorPipeline(output: dynamicRange) }

    public var fileExtension: String { fileType.fileExtension }
    public var estimatedFileSize: Int64 { estimatedFileSize(duration: range.duration) }

    public func estimatedFileSize(duration: Time) -> Int64 {
        ExportSettings.bytes(bitsPerSecond: videoBitsPerSecond + audio.bitsPerSecond, duration: duration)
    }
}

public struct ExportPreset: Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var settings: ExportSettings

    public static let youTube4K60 = ExportPreset(
        id: "youtube4k60", title: "YouTube 4K60",
        settings: ExportSettings(codec: .hevc, resolution: .uhd4K, frameRate: .fps60, bitrate: .auto(.high),
                                 keyframeInterval: 0.5, audio: .aac(.kbps320), fileType: .mp4))
    public static let youTube1080p60 = ExportPreset(
        id: "youtube1080p60", title: "YouTube 1080p60",
        settings: ExportSettings(codec: .h264, resolution: .fullHD1080, frameRate: .fps60, bitrate: .auto(.high),
                                 keyframeInterval: 0.5, audio: .aac(.kbps256), fileType: .mp4))
    public static let vertical = ExportPreset(
        id: "vertical1080x1920", title: "TikTok / Reels / Shorts 1080×1920",
        settings: ExportSettings(codec: .h264, resolution: .custom(width: 1080, height: 1920), frameRate: .fps30,
                                 bitrate: .auto(.high), keyframeInterval: 1, audio: .aac(.kbps256), fileType: .mp4))
    public static let instagramSquare = ExportPreset(
        id: "instagramSquare", title: "Instagram square",
        settings: ExportSettings(codec: .h264, resolution: .custom(width: 1080, height: 1080), frameRate: .fps30,
                                 bitrate: .auto(.high), keyframeInterval: 1, audio: .aac(.kbps192), fileType: .mp4))
    public static let proResMaster = ExportPreset(
        id: "proResMaster", title: "ProRes master",
        settings: ExportSettings(codec: .proRes422HQ, resolution: .project, frameRate: .project,
                                 bitrate: .auto(.best), keyframeInterval: 0, audio: .pcm, fileType: .mov))
    public static let smallFile = ExportPreset(
        id: "smallFile", title: "Small file",
        settings: ExportSettings(codec: .hevc, resolution: .hd720, frameRate: .fps30, bitrate: .auto(.low),
                                 keyframeInterval: 2, audio: .aac(.kbps128), fileType: .mp4))

    public static let all: [ExportPreset] = [youTube4K60, youTube1080p60, vertical, instagramSquare, proResMaster,
                                             smallFile]
}

// MARK: Sound only

public enum AudioExportFormat: Hashable, Codable, Sendable {
    case m4a(AACBitrate)
    /// 24-bit, 48 kHz stereo.
    case wav

    public var fileExtension: String {
        switch self {
        case .m4a: return "m4a"
        case .wav: return "wav"
        }
    }

    public var title: String {
        switch self {
        case .m4a(let rate): return "M4A (AAC \(rate.title))"
        case .wav: return "WAV (uncompressed)"
        }
    }

    public var bitsPerSecond: Int {
        switch self {
        case .m4a(let rate): return rate.rawValue * 1000
        case .wav: return 48_000 * 2 * 24
        }
    }
}

/// The soundtrack alone.
public struct AudioExportSettings: Hashable, Codable, Sendable {
    public var format: AudioExportFormat
    public var range: ExportRange
    /// As `ExportSettings.loudnessTarget`.
    public var loudnessTarget: LoudnessTarget? = nil

    public init(format: AudioExportFormat = .m4a(.kbps256), range: ExportRange = .whole,
                loudnessTarget: LoudnessTarget? = nil) {
        self.format = format; self.range = range; self.loudnessTarget = loudnessTarget
    }

    public func resolvedRange(for project: Project) throws -> TimeRange {
        guard let range = range.resolve(in: project) else { throw ExportSettingsError.emptyRange }
        return range
    }

    public func estimatedFileSize(duration: Time) -> Int64 {
        ExportSettings.bytes(bitsPerSecond: format.bitsPerSecond, duration: duration)
    }
}
