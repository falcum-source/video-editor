import Foundation

// Ready-made exports for where gaming and social creators post: picture size, frame rate, bitrate, codec and sound
// each site handles well, and the limits each site has (length, file size, shape), checked against a project
// before it is exported (`PlatformPreset.warnings`). The sites change their limits now and then: the numbers here
// are what they published by the end of 2026, kept in one place so they are easy to update.
// Docs: docs/effects-and-keyframes.md, "Export".

/// Where a video goes.
public enum SocialPlatform: String, Codable, CaseIterable, Sendable, Identifiable {
    case tikTok, youTubeShorts, instagramReels, youTube, twitch, discord, x

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .tikTok: return "TikTok"
        case .youTubeShorts: return "YouTube Shorts"
        case .instagramReels: return "Instagram Reels"
        case .youTube: return "YouTube"
        case .twitch: return "Twitch"
        case .discord: return "Discord"
        case .x: return "X"
        }
    }

    /// Shown tall (9:16) and full screen, with the app's buttons and captions over the picture (SafeZones.swift).
    public var isVertical: Bool { self == .tikTok || self == .youTubeShorts || self == .instagramReels }
}

/// The shape a site shows best.
public enum PlatformShape: String, Codable, Sendable {
    case vertical, landscape, any
}

/// One ready-made export for a site.
public struct PlatformPreset: Hashable, Sendable, Identifiable {
    public var id: String
    public var platform: SocialPlatform
    public var title: String
    public var settings: ExportSettings
    /// The longest video the site takes (nil: no limit worth warning about).
    public var maxDuration: Time?
    /// Shorter than this the site refuses it or treats it badly (nil: none).
    public var minDuration: Time?
    /// The largest file the site takes (nil: none worth warning about).
    public var maxFileBytes: Int64?
    public var shape: PlatformShape
    /// Plain words about the site's limits, for a line under the preset.
    public var note: String

    public init(id: String, platform: SocialPlatform, title: String, settings: ExportSettings, maxDuration: Time? = nil,
                minDuration: Time? = nil, maxFileBytes: Int64? = nil, shape: PlatformShape = .any, note: String = "") {
        self.id = id; self.platform = platform; self.title = title; self.settings = settings
        self.maxDuration = maxDuration; self.minDuration = minDuration; self.maxFileBytes = maxFileBytes
        self.shape = shape; self.note = note
    }

    /// As one of the export screen's presets.
    public var exportPreset: ExportPreset { ExportPreset(id: id, title: title, settings: settings) }

    public static func preset(_ id: String) -> PlatformPreset? { all.first { $0.id == id } }
    public static func presets(for platform: SocialPlatform) -> [PlatformPreset] { all.filter { $0.platform == platform } }

    // MARK: The presets

    private static let vertical1080 = ExportResolution.custom(width: 1080, height: 1920)

    public static let tikTok = PlatformPreset(
        id: "tiktok", platform: .tikTok, title: "TikTok 1080×1920",
        settings: ExportSettings(codec: .h264, resolution: vertical1080, frameRate: .fps60, bitrate: .custom(mbps: 16),
                                 keyframeInterval: 1, audio: .aac(.kbps256), fileType: .mp4),
        maxDuration: Time(seconds: 600), minDuration: Time(seconds: 3), maxFileBytes: 4_000_000_000,
        shape: .vertical, note: "Up to 10 minutes uploaded from the app, 1080×1920, 60 fps.")

    public static let youTubeShorts = PlatformPreset(
        id: "youtubeShorts", platform: .youTubeShorts, title: "YouTube Shorts 1080×1920",
        settings: ExportSettings(codec: .h264, resolution: vertical1080, frameRate: .fps60, bitrate: .custom(mbps: 16),
                                 keyframeInterval: 0.5, audio: .aac(.kbps320), fileType: .mp4),
        maxDuration: Time(seconds: 180), shape: .vertical,
        note: "Up to 3 minutes, vertical or square. Longer videos become regular YouTube videos.")

    public static let instagramReels = PlatformPreset(
        id: "instagramReels", platform: .instagramReels, title: "Instagram Reels 1080×1920",
        settings: ExportSettings(codec: .h264, resolution: vertical1080, frameRate: .fps30, bitrate: .custom(mbps: 12),
                                 keyframeInterval: 1, audio: .aac(.kbps256), fileType: .mp4),
        maxDuration: Time(seconds: 180), minDuration: Time(seconds: 3), maxFileBytes: 4_000_000_000,
        shape: .vertical, note: "Up to 3 minutes, 30 fps; Instagram re-encodes anything above.")

    // YouTube's recommended upload bitrates (SDR, H.264): 1080p 8 / 12 Mbit/s at 30 / 60 fps, 4K 45 / 68.
    public static let youTube1080p30 = PlatformPreset(
        id: "youtube1080p30", platform: .youTube, title: "YouTube 1080p",
        settings: ExportSettings(codec: .h264, resolution: .fullHD1080, frameRate: .fps30, bitrate: .custom(mbps: 10),
                                 keyframeInterval: 0.5, audio: .aac(.kbps320), fileType: .mp4),
        maxDuration: Time(seconds: 12 * 3600), shape: .landscape, note: "Up to 12 hours.")

    public static let youTube1080p60 = PlatformPreset(
        id: "youtube1080p60pf", platform: .youTube, title: "YouTube 1080p60",
        settings: ExportSettings(codec: .h264, resolution: .fullHD1080, frameRate: .fps60, bitrate: .custom(mbps: 15),
                                 keyframeInterval: 0.5, audio: .aac(.kbps320), fileType: .mp4),
        maxDuration: Time(seconds: 12 * 3600), shape: .landscape, note: "Up to 12 hours; 60 fps for gameplay.")

    public static let youTube4K = PlatformPreset(
        id: "youtube4k30", platform: .youTube, title: "YouTube 4K",
        settings: ExportSettings(codec: .hevc, resolution: .uhd4K, frameRate: .fps30, bitrate: .custom(mbps: 45),
                                 keyframeInterval: 0.5, audio: .aac(.kbps320), fileType: .mp4),
        maxDuration: Time(seconds: 12 * 3600), shape: .landscape,
        note: "HEVC. YouTube gives 4K uploads a better encode, even when watched at 1080p.")

    public static let youTube4K60 = PlatformPreset(
        id: "youtube4k60pf", platform: .youTube, title: "YouTube 4K60",
        settings: ExportSettings(codec: .hevc, resolution: .uhd4K, frameRate: .fps60, bitrate: .custom(mbps: 68),
                                 keyframeInterval: 0.5, audio: .aac(.kbps320), fileType: .mp4),
        maxDuration: Time(seconds: 12 * 3600), shape: .landscape, note: "HEVC, 60 fps.")

    public static let twitchClip = PlatformPreset(
        id: "twitchClip", platform: .twitch, title: "Twitch clip 1080p60",
        settings: ExportSettings(codec: .h264, resolution: .fullHD1080, frameRate: .fps60, bitrate: .custom(mbps: 8),
                                 keyframeInterval: 2, audio: .aac(.kbps192), fileType: .mp4),
        maxDuration: Time(seconds: 60), maxFileBytes: 10_000_000_000, shape: .landscape,
        note: "Clips are up to a minute; uploads up to 10 GB.")

    /// Discord's upload limits: 10 MB without Nitro, 50 MB with Nitro Basic, 500 MB with Nitro. The bitrate comes
    /// from the length (`ExportSettings.sizeTarget`), and the size steps down when it would be too thin.
    public static let discord10 = discord(megabytes: 10, resolution: .hd720, frameRate: .fps30, title: "Discord 10 MB",
                                          note: "Fits the free upload limit; the picture gets smaller for long videos.")
    public static let discord50 = discord(megabytes: 50, resolution: .fullHD1080, frameRate: .fps60,
                                          title: "Discord 50 MB (Nitro Basic)", note: "Fits Nitro Basic's limit.")
    public static let discord500 = discord(megabytes: 500, resolution: .fullHD1080, frameRate: .fps60,
                                           title: "Discord 500 MB (Nitro)", note: "Fits Nitro's limit.")

    private static func discord(megabytes: Int64, resolution: ExportResolution, frameRate: ExportFrameRate,
                                title: String, note: String) -> PlatformPreset {
        // H.264 in .mp4: what Discord plays inline on every device.
        PlatformPreset(
            id: "discord\(megabytes)", platform: .discord, title: title,
            settings: ExportSettings(codec: .h264, resolution: resolution, frameRate: frameRate,
                                     bitrate: .custom(mbps: 12), keyframeInterval: 2, audio: .aac(.kbps192),
                                     fileType: .mp4, sizeTarget: .megabytes(Double(megabytes))),
            maxFileBytes: megabytes * 1_000_000, note: note)
    }

    public static let x = PlatformPreset(
        id: "x1080p", platform: .x, title: "X 1080p",
        settings: ExportSettings(codec: .h264, resolution: .fullHD1080, frameRate: .fps60, bitrate: .custom(mbps: 12),
                                 keyframeInterval: 1, audio: .aac(.kbps192), fileType: .mp4,
                                 sizeTarget: .megabytes(512)),
        maxDuration: Time(seconds: 140), minDuration: Time(seconds: 0.5), maxFileBytes: 512_000_000,
        note: "Up to 2 minutes 20 seconds and 512 MB without Premium.")

    public static let all: [PlatformPreset] = [tikTok, youTubeShorts, instagramReels, youTube1080p30, youTube1080p60,
                                               youTube4K, youTube4K60, twitchClip, discord10, discord50, discord500, x]

    // MARK: Checks

    /// What the site would object to for this project exported with `settings` (default: the preset's own, with
    /// the range the caller chose put in). Empty when all is well.
    public func warnings(for project: Project, settings: ExportSettings? = nil) -> [PlatformWarning] {
        let settings = settings ?? self.settings
        var found: [PlatformWarning] = []
        guard let range = settings.range.resolve(in: project) else { return [.emptyRange] }
        let length = range.duration
        if let maxDuration, length > maxDuration {
            found.append(.tooLong(platform: platform, length: length, max: maxDuration))
        }
        if let minDuration, length < minDuration {
            found.append(.tooShort(platform: platform, length: length, min: minDuration))
        }
        let size = settings.resolution.size(projectWidth: project.settings.width, projectHeight: project.settings.height)
        switch shape {
        case .vertical where size.width >= size.height:
            found.append(.notVertical(platform: platform))
        case .landscape where size.width < size.height:
            found.append(.notLandscape(platform: platform))
        default: break
        }
        // The output frame differs in shape from the project: clips are laid out again (fit mode), which may crop.
        let projectWide = project.settings.width >= project.settings.height
        if (size.width >= size.height) != projectWide, project.settings.width != project.settings.height {
            found.append(.reframed(from: project.settings.width, project.settings.height, to: size.width, size.height))
        }
        var targetTooSmall = false
        if let target = settings.sizeTarget, settings.codec.hasBitrate {
            do {
                let resolved = try settings.resolved(for: project)
                if resolved.width < size.width || resolved.height < size.height {
                    found.append(.resolutionLowered(width: resolved.width, height: resolved.height, target: target.bytes))
                }
            } catch ExportSettingsError.targetSizeTooSmall(_, let minimum) {
                targetTooSmall = true
                found.append(.sizeTargetTooSmall(minimum: minimum))
            } catch {}
        }
        if let maxFileBytes, !targetTooSmall {
            let estimate = settings.estimatedFileSize(duration: length, project: project.settings)
            if estimate > maxFileBytes {
                found.append(.fileTooLarge(platform: platform, estimate: estimate, max: maxFileBytes))
            }
        }
        return found
    }
}

/// Something a site would object to, in words for the user.
public enum PlatformWarning: Hashable, Sendable {
    case emptyRange
    case tooLong(platform: SocialPlatform, length: Time, max: Time)
    case tooShort(platform: SocialPlatform, length: Time, min: Time)
    case notVertical(platform: SocialPlatform)
    case notLandscape(platform: SocialPlatform)
    /// The export's shape isn't the project's: every clip is laid out again by its fit mode.
    case reframed(from: Int, Int, to: Int, Int)
    case fileTooLarge(platform: SocialPlatform, estimate: Int64, max: Int64)
    case sizeTargetTooSmall(minimum: Int64)
    /// A size target made the picture smaller than the preset's.
    case resolutionLowered(width: Int, height: Int, target: Int64)

    /// True for what makes the site refuse the video (the others are advice).
    public var isBlocking: Bool {
        switch self {
        case .emptyRange, .tooLong, .fileTooLarge, .sizeTargetTooSmall: return true
        case .tooShort, .notVertical, .notLandscape, .reframed, .resolutionLowered: return false
        }
    }

    public var message: String {
        switch self {
        case .emptyRange:
            return "The part of the timeline to export is empty."
        case .tooLong(let platform, let length, let max):
            return "\(platform.title) takes videos up to \(PlatformWarning.clock(max)); this one is "
                + "\(PlatformWarning.clock(length)). Export a shorter part (set in and out)."
        case .tooShort(let platform, let length, let min):
            return "\(platform.title) wants at least \(PlatformWarning.clock(min)); this one is \(PlatformWarning.clock(length))."
        case .notVertical(let platform):
            return "\(platform.title) shows tall videos full screen; this export isn't tall."
        case .notLandscape(let platform):
            return "\(platform.title) shows wide videos best; this export is tall."
        case .reframed(let pw, let ph, let w, let h):
            return "The project is \(pw) × \(ph) and the export \(w) × \(h): clips are laid out again by their fit "
                + "mode, so edges may be cut off. Check the preview in that shape."
        case .fileTooLarge(let platform, let estimate, let max):
            return "About \(ExportSettingsError.megabytes(estimate)): more than \(platform.title)'s "
                + "\(ExportSettingsError.megabytes(max)). Choose a lower bitrate or a target size."
        case .sizeTargetTooSmall(let minimum):
            return "The target size is too small for this length: it needs at least "
                + "\(ExportSettingsError.megabytes(minimum)). Export a shorter part."
        case .resolutionLowered(let w, let h, let target):
            return "To stay under \(ExportSettingsError.megabytes(target)) the video is made \(w) × \(h)."
        }
    }

    /// "1:05" or "1:02:03".
    static func clock(_ time: Time) -> String {
        let total = Int(time.seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}
