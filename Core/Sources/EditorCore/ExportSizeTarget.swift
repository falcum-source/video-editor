import Foundation

// A target file size for any export ("at most 10 MB for Discord"): the bitrate is worked out from the length of the
// stretch, the sound and some headroom, the size can step down when the bitrate would be too thin for the picture,
// and a second pass corrects the budget when the first file still came out too large (`ExportSizeTarget.corrected`).
// Docs: docs/effects-and-keyframes.md, "Export".

/// The most bytes an export may take. Plain value, part of `ExportSettings.sizeTarget`.
public struct ExportSizeTarget: Hashable, Codable, Sendable {
    /// The limit in bytes (1 MB = 1 000 000 bytes: a little under what sites that count in MiB allow).
    public var bytes: Int64
    /// Step the picture down (1080p, 720p, 540p…, keeping its shape) when the bitrate would be too thin for it.
    public var lowerResolutionIfNeeded: Bool
    /// Fraction of the limit kept free, for the encoder's rate control overshooting (it isn't exact).
    public var headroom: Double
    /// Scales the budget; below 1 after a first pass came out too large (`corrected(...)`).
    public var correction: Double

    public init(bytes: Int64, lowerResolutionIfNeeded: Bool = true, headroom: Double = 0.05, correction: Double = 1) {
        self.bytes = bytes; self.lowerResolutionIfNeeded = lowerResolutionIfNeeded
        self.headroom = headroom; self.correction = correction
    }

    /// Decimal megabytes.
    public static func megabytes(_ mb: Double, lowerResolutionIfNeeded: Bool = true) -> ExportSizeTarget {
        ExportSizeTarget(bytes: Int64((mb * 1_000_000).rounded()), lowerResolutionIfNeeded: lowerResolutionIfNeeded)
    }

    private enum CodingKeys: String, CodingKey { case bytes, lowerResolutionIfNeeded, headroom, correction }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bytes = try c.decode(Int64.self, forKey: .bytes)
        lowerResolutionIfNeeded = try c.decodeIfPresent(Bool.self, forKey: .lowerResolutionIfNeeded) ?? true
        headroom = try c.decodeIfPresent(Double.self, forKey: .headroom) ?? 0.05
        correction = try c.decodeIfPresent(Double.self, forKey: .correction) ?? 1
    }

    /// Below this the picture falls apart whatever its size.
    public static let minimumVideoBitsPerSecond = 150_000
    /// The boxes (long side, short side) stepping down goes through, largest first.
    static let steps: [(long: Int, short: Int)] = [(3840, 2160), (2560, 1440), (1920, 1080), (1280, 720),
                                                   (960, 540), (854, 480), (640, 360)]

    /// The budget's bytes after headroom and correction, kept sane.
    var budgetBytes: Double {
        let headroom = self.headroom.isFinite ? min(max(self.headroom, 0), 0.5) : 0.05
        let correction = self.correction.isFinite ? min(max(self.correction, 0.1), 1) : 1
        return Double(max(0, bytes)) * (1 - headroom) * correction
    }

    /// Works out the picture size, video bitrate and sound for this target. `normalVideoBitsPerSecond` is what the
    /// settings would give without a target: the target is a ceiling, so a short export isn't blown up to fill it.
    /// Throws `ExportSettingsError.targetSizeTooSmall` when even the thinnest picture wouldn't fit.
    public func plan(codec: ExportCodec, width: Int, height: Int, fps: Double, audio: ExportAudio, duration: Time,
                     normalVideoBitsPerSecond: Int) throws -> ExportSizePlan {
        let seconds = max(duration.seconds, 1.0 / 1000)
        // `ExportSettings.bytes` adds 1% for the container: taken off here, so the estimate lands on the budget.
        let totalBits = budgetBytes * 8 / 1.01 / seconds
        var sound = audio
        var video = totalBits - Double(sound.bitsPerSecond)
        var loweredAudio = false
        // A tight budget: AAC above 128 kbit/s gives way first (sound is a small part of a good picture's rate).
        if case .aac(let rate) = sound, rate != .kbps128, video < Double(sound.bitsPerSecond) * 8 {
            sound = .aac(.kbps128)
            video = totalBits - Double(sound.bitsPerSecond)
            loweredAudio = true
        }
        guard video >= Double(ExportSizeTarget.minimumVideoBitsPerSecond) else {
            throw ExportSettingsError.targetSizeTooSmall(target: bytes, minimum: minimumBytes(audio: sound, duration: duration))
        }
        var w = width, h = height
        var loweredSize = false
        if lowerResolutionIfNeeded {
            while ExportSizeTarget.bitsPerPixel(video, width: w, height: h, fps: fps) < codec.minimumBitsPerPixel,
                  let smaller = ExportSizeTarget.stepDown(width: w, height: h) {
                (w, h) = smaller
                loweredSize = true
            }
        }
        let chosen = min(Int(video), max(normalVideoBitsPerSecond, ExportSizeTarget.minimumVideoBitsPerSecond))
        let estimate = ExportSettings.bytes(bitsPerSecond: chosen + sound.bitsPerSecond, duration: duration)
        return ExportSizePlan(width: w, height: h, videoBitsPerSecond: chosen, audio: sound,
                              loweredResolution: loweredSize, loweredAudio: loweredAudio, estimatedBytes: estimate)
    }

    /// The smallest target that still works for this sound and length (the thinnest picture), in bytes.
    public func minimumBytes(audio: ExportAudio, duration: Time) -> Int64 {
        let bits = Double(ExportSizeTarget.minimumVideoBitsPerSecond + audio.bitsPerSecond)
        let budgetShare = budgetBytes / Double(max(1, bytes))
        let needed = bits * max(0, duration.seconds) / 8 * 1.01 / max(budgetShare, 0.01)
        return Int64(needed.rounded(.up))
    }

    /// Bits per pixel per frame at a bitrate.
    public static func bitsPerPixel(_ bitsPerSecond: Double, width: Int, height: Int, fps: Double) -> Double {
        let pixels = Double(max(1, width) * max(1, height)) * max(fps, 1)
        return bitsPerSecond / pixels
    }

    /// The next smaller size that keeps the shape: the picture fitted in the next box (turned its way) that makes it
    /// clearly smaller. Nil at the smallest box (640 × 360).
    static func stepDown(width: Int, height: Int) -> (Int, Int)? {
        let long = Double(max(1, max(width, height))), short = Double(max(1, min(width, height)))
        for box in steps {
            let scale = min(Double(box.long) / long, Double(box.short) / short)
            if scale < 0.95 {
                return (ExportResolution.even(Double(width) * scale), ExportResolution.even(Double(height) * scale))
            }
        }
        return nil
    }

    /// The second pass: when the first file came out larger than the limit, a target whose budget is scaled down by
    /// how much it overshot (and a little more). Nil when the file fits.
    public func corrected(actualBytes: Int64) -> ExportSizeTarget? {
        guard actualBytes > bytes, actualBytes > 0 else { return nil }
        var next = self
        let ratio = Double(bytes) / Double(actualBytes)
        next.correction = max(0.1, min(1, correction * ratio * 0.97))
        return next
    }
}

/// What a size target works out to for one export.
public struct ExportSizePlan: Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var videoBitsPerSecond: Int
    public var audio: ExportAudio
    /// The picture was made smaller than asked so the bitrate isn't too thin for it.
    public var loweredResolution: Bool
    /// The sound went down to AAC 128 kbit/s to leave the picture more.
    public var loweredAudio: Bool
    public var estimatedBytes: Int64

    public init(width: Int, height: Int, videoBitsPerSecond: Int, audio: ExportAudio, loweredResolution: Bool,
                loweredAudio: Bool, estimatedBytes: Int64) {
        self.width = width; self.height = height; self.videoBitsPerSecond = videoBitsPerSecond; self.audio = audio
        self.loweredResolution = loweredResolution; self.loweredAudio = loweredAudio
        self.estimatedBytes = estimatedBytes
    }
}

extension ExportCodec {
    /// Below this many bits per pixel per frame the picture breaks up visibly (fast game footage first): a size
    /// target steps the size down instead. HEVC gets by with about 60% of H.264.
    public var minimumBitsPerPixel: Double {
        switch self {
        case .h264: return 0.035
        case .hevc, .hevcAlpha: return 0.021
        case .proRes422, .proRes422HQ: return 0
        }
    }
}
