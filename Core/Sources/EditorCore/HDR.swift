import Foundation

// HDR: what a file's picture is (SDR, HLG or PQ), what the project draws in, how HDR pictures are brought down to SDR,
// and the transfer functions the engine's kernels follow (App/Sources/Engine/Color/HDRKernels.metal mirrors
// `HDRMath`). Plain values and maths; the engine does the drawing.
//
// One scale is used throughout: linear light where 1.0 is reference white, the white of an SDR picture and of
// titles and graphics, which an HDR picture shows at 203 nits (ITU-R BT.2408). HDR highlights go above 1.

/// How a file's picture values turn into light.
public enum TransferFunction: String, Codable, CaseIterable, Sendable {
    /// Rec. 709 / sRGB (SDR).
    case sdr
    /// Hybrid log-gamma (ITU-R BT.2100): iPhone HDR video, and Dolby Vision profile 8.4's base layer.
    case hlg
    /// Perceptual quantizer (SMPTE ST 2084, HDR10 and most Dolby Vision).
    case pq
}

/// A file's colour primaries.
public enum ColorPrimariesKind: String, Codable, CaseIterable, Sendable {
    case rec709, p3, rec2020
}

/// What a video file's picture is, read at import. Saved on its media item (`MediaItem.color`).
public struct MediaColorInfo: Hashable, Codable, Sendable {
    public var transfer: TransferFunction
    public var primaries: ColorPrimariesKind
    /// Recorded as Dolby Vision (an iPhone's HDR video is Dolby Vision 8.4: HLG underneath, which is what is drawn).
    public var dolbyVision: Bool
    /// Bits per colour value (8 or 10), when the file says.
    public var bitDepth: Int?

    public init(transfer: TransferFunction = .sdr, primaries: ColorPrimariesKind = .rec709, dolbyVision: Bool = false,
                bitDepth: Int? = nil) {
        self.transfer = transfer; self.primaries = primaries; self.dolbyVision = dolbyVision; self.bitDepth = bitDepth
    }

    public static let sdr = MediaColorInfo()

    public var isHDR: Bool { transfer != .sdr }

    /// What to show for it: "HDR (HLG, Dolby Vision)", "HDR (PQ)", "SDR".
    public var title: String {
        switch transfer {
        case .sdr: return "SDR"
        case .hlg: return dolbyVision ? "HDR (Dolby Vision, HLG)" : "HDR (HLG)"
        case .pq: return dolbyVision ? "HDR (Dolby Vision, PQ)" : "HDR (PQ)"
        }
    }

    /// From what a file's format description says (AVFoundation / Core Video's colour strings, such as
    /// "ITU_R_2100_HLG", "SMPTE_ST_2084_PQ", "ITU_R_2020"). `dolbyVision`: the file has a Dolby Vision
    /// configuration (or is 'dvh1'). Dolby Vision without a transfer function of its own is taken as PQ, which
    /// profiles 5 and 8.1 are; 8.4 (iPhone) says HLG.
    public static func detect(transferFunction: String?, primaries: String?, dolbyVision: Bool = false,
                              bitDepth: Int? = nil) -> MediaColorInfo {
        let t = (transferFunction ?? "").uppercased()
        let transfer: TransferFunction
        if t.contains("HLG") {
            transfer = .hlg
        } else if t.contains("2084") || t.contains("PQ") {
            transfer = .pq
        } else {
            transfer = dolbyVision && t.isEmpty ? .pq : .sdr
        }
        let p = (primaries ?? "").uppercased()
        let prim: ColorPrimariesKind
        if p.contains("2020") {
            prim = .rec2020
        } else if p.contains("P3") {
            prim = .p3
        } else {
            prim = transfer == .sdr ? .rec709 : .rec2020
        }
        return MediaColorInfo(transfer: transfer, primaries: prim, dolbyVision: dolbyVision, bitDepth: bitDepth)
    }
}

extension MediaItem {
    /// True for a video recorded in HDR (HLG or PQ). False when it is SDR or wasn't read (older projects).
    public var isHDR: Bool { color?.isHDR ?? false }
}

/// What the project's picture is drawn and exported in.
public enum ProjectDynamicRange: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Rec. 709: what every screen shows. HDR clips are brought down to it (`HDRToneMapping`).
    case sdr
    /// Rec. 2100 HLG (BT.2020): what iPhones record and YouTube, Instagram and the Photos app take.
    case hlg
    /// Rec. 2100 PQ (BT.2020), as HDR10.
    case pq

    public var id: String { rawValue }
    public var isHDR: Bool { self != .sdr }

    public var title: String {
        switch self {
        case .sdr: return "SDR (Rec. 709)"
        case .hlg: return "HDR (HLG)"
        case .pq: return "HDR (PQ)"
        }
    }

    /// The transfer function its frames are encoded with.
    public var transfer: TransferFunction {
        switch self {
        case .sdr: return .sdr
        case .hlg: return .hlg
        case .pq: return .pq
        }
    }
}

/// How a clip recorded in HDR is brought down to SDR, in an SDR project or an SDR export. Its SDR parts (up to
/// reference white) stay as they are with `.clip`; the others keep some or all of the highlights.
public enum HDRToneMapping: String, Codable, CaseIterable, Sendable, Identifiable {
    /// The system's own conversion (AVFoundation's, as the Photos app shows it). When another clip of the same
    /// project uses one of the methods below, the engine draws every HDR clip itself and this is `.natural`.
    case automatic
    /// Highlights rolled off smoothly above about three quarters of white: bright and natural.
    case natural
    /// More of the highlights kept (the roll-off starts at half white): flatter, for skies and lamps.
    case highlights
    /// Everything above reference white cut off, as an SDR camera would: the clip's SDR part exactly as recorded.
    case clip

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .natural: return "Natural"
        case .highlights: return "Keep highlights"
        case .clip: return "Clip highlights"
        }
    }

    /// Where the roll-off starts (linear, reference white 1). 1 for `.clip`: nothing is rolled off.
    public var knee: Double {
        switch self {
        case .automatic, .natural: return 0.75
        case .highlights: return 0.5
        case .clip: return 1
        }
    }

    /// The method the engine draws for a clip set to this when it draws HDR clips itself.
    public var drawn: HDRToneMapping { self == .automatic ? .natural : self }

    /// One brightness (linear, reference white 1, HDR highlights above) brought into 0…1: the same below the
    /// knee, then a curve that leaves it at the same slope and comes up to 1 only far above white, so highlights
    /// keep their detail instead of clipping.
    public func curve(_ x: Double) -> Double {
        let k = drawn.knee
        guard x.isFinite else { return x > 0 ? 1 : 0 }
        guard x > k else { return x }
        guard k < 1 else { return 1 }
        return k + (1 - k) * (1 - exp(-(x - k) / (1 - k)))
    }

    /// A colour brought down by its brightest component, so its hue and saturation are kept (a bright sky stays
    /// blue rather than going white or cyan).
    public func map(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let m = max(rgb.0, max(rgb.1, rgb.2))
        guard m > 0 else { return rgb }
        let s = curve(m) / m
        return (rgb.0 * s, rgb.1 * s, rgb.2 * s)
    }
}

/// How the compositor draws a project: decided from the project and what it is drawn for.
public enum ColorPipeline: Hashable, Sendable {
    /// Rec. 709 in 8 bits, as before HDR: the system converts every HDR clip (`HDRToneMapping.automatic`). Fast.
    case sdr
    /// Rec. 709 out, but HDR clips come in as recorded and are brought down by the engine with each clip's method.
    case sdrToneMapped
    /// HDR out (BT.2020, HLG or PQ), drawn in 16-bit floating point with SDR clips at reference white.
    case hdr(TransferFunction)

    public var isHDR: Bool { if case .hdr = self { return true } else { return false } }
    /// Whether HDR sources come to the compositor as recorded (not converted by the system).
    public var takesHDRSources: Bool { self != .sdr }

    /// A short name for caches and logs.
    public var key: String {
        switch self {
        case .sdr: return "sdr"
        case .sdrToneMapped: return "sdr-tm"
        case .hdr(let t): return t.rawValue
        }
    }
}

extension Project {
    /// Every clip on the timeline and in compound clips.
    private var allClips: [Clip] {
        tracks.flatMap(\.clips) + nested.flatMap { $0.tracks.flatMap(\.clips) }
    }

    /// Whether any HDR video is on the timeline (or in a compound clip).
    public var hasHDRClips: Bool {
        let hdr = Set(media.filter(\.isHDR).map(\.id))
        return !hdr.isEmpty && allClips.contains { hdr.contains($0.mediaID) }
    }

    /// How to draw for `output` (nil: the project's own dynamic range, as the preview shows it).
    public func colorPipeline(output: ProjectDynamicRange? = nil) -> ColorPipeline {
        let range = output ?? settings.dynamicRange
        if range.isHDR { return .hdr(range.transfer) }
        let hdr = Set(media.filter(\.isHDR).map(\.id))
        guard !hdr.isEmpty else { return .sdr }
        let ownMethod = allClips.contains { hdr.contains($0.mediaID) && ($0.toneMapping ?? .automatic) != .automatic }
        return ownMethod ? .sdrToneMapped : .sdr
    }

    /// The media item of the video clip that starts first on the main timeline (the lowest track first on a tie).
    public var firstVideoItem: MediaItem? {
        var best: (Time, MediaItem)?
        for track in videoTracks {
            for clip in track.clips {
                guard let item = mediaItem(clip.mediaID), item.kind == .video else { continue }
                if best == nil || clip.start < best!.0 { best = (clip.start, item) }
                break   // clips are in time order: the first video on the track is its earliest
            }
        }
        return best?.1
    }

    /// The HDR the project could switch to, to show the user ("This video is HDR: make the project HDR?"), as the
    /// first video sets the frame rate: when the dynamic range was never picked (`ProjectSettings
    /// .dynamicRangeChosen`), the project is SDR and the first video on its timeline is HDR. HLG for an HLG or
    /// Dolby Vision 8.4 video, PQ for a PQ one. nil: nothing to suggest.
    public var suggestedDynamicRange: ProjectDynamicRange? {
        guard !settings.dynamicRangeChosen, settings.dynamicRange == .sdr,
              let first = firstVideoItem, let color = first.color, color.isHDR else { return nil }
        return color.transfer == .pq ? .pq : .hlg
    }

    /// Sets what the project draws and exports in; it counts as picked from then on, so nothing more is suggested.
    /// Clips keep their tone mapping choice (used again if the project goes back to SDR). True if anything changed.
    @discardableResult
    public mutating func setDynamicRange(_ range: ProjectDynamicRange) -> Bool {
        let before = settings
        settings.dynamicRange = range
        settings.dynamicRangeChosen = true
        return settings != before
    }

    /// Sets an HDR clip's tone mapping (nil or `.automatic`: the system's). Throws `EditError.noSuchClip` for no such
    /// clip and `.trackLocked` on a locked track. Clips of SDR media take it too (it does nothing for them), so a
    /// choice survives a relink.
    public mutating func setToneMapping(_ method: HDRToneMapping?, for clipID: UUID) throws {
        guard let at = locate(clipID) else { throw EditError.noSuchClip }
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        tracks[at.track].clips[at.clip].toneMapping = method == .automatic ? nil : method
    }
}

/// The transfer functions, as the kernels compute them (HDRKernels.metal). Linear values are relative to reference
/// white (1 = 203 nits); HLG is shown as on a 1000-nit display (BT.2100's system gamma 1.2), as BT.2408 does.
public enum HDRMath {
    public static let referenceWhiteNits = 203.0
    /// The display HLG is decoded for, and encoded from.
    public static let hlgDisplayPeakNits = 1000.0
    /// BT.2020's luminance weights (for HLG's system gamma).
    public static let luma2020 = (0.2627, 0.6780, 0.0593)

    // PQ (SMPTE ST 2084)
    static let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128
    static let c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32

    /// Nits (0…10 000) to a PQ value (0…1).
    public static func pqEncode(nits: Double) -> Double {
        let y = min(max(nits / 10_000, 0), 1)
        let p = pow(y, m1)
        return pow((c1 + c2 * p) / (1 + c3 * p), m2)
    }

    /// A PQ value (0…1) to nits.
    public static func pqDecode(_ e: Double) -> Double {
        let p = pow(min(max(e, 0), 1), 1 / m2)
        return 10_000 * pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
    }

    // HLG (BT.2100)
    static let a = 0.17883277, b = 1 - 4 * 0.17883277, c = 0.5 - 0.17883277 * log(4 * 0.17883277)

    /// Scene light (0…1) to an HLG value.
    public static func hlgOETF(_ e: Double) -> Double {
        let x = max(e, 0)
        return x <= 1.0 / 12 ? sqrt(3 * x) : a * log(12 * x - b) + c
    }

    /// An HLG value to scene light (0…1).
    public static func hlgInverseOETF(_ v: Double) -> Double {
        let x = max(v, 0)
        return x <= 0.5 ? x * x / 3 : (exp((x - c) / a) + b) / 12
    }

    static let hlgGamma = 1.2

    private static func luma(_ c: (Double, Double, Double)) -> Double {
        luma2020.0 * c.0 + luma2020.1 * c.1 + luma2020.2 * c.2
    }

    /// HLG values (BT.2020) to linear light relative to reference white.
    public static func hlgDecode(_ v: (Double, Double, Double)) -> (Double, Double, Double) {
        let e = (hlgInverseOETF(v.0), hlgInverseOETF(v.1), hlgInverseOETF(v.2))
        let ys = luma(e)
        let k = hlgDisplayPeakNits * pow(max(ys, 0), hlgGamma - 1) / referenceWhiteNits
        return (e.0 * k, e.1 * k, e.2 * k)
    }

    /// Linear light relative to reference white (BT.2020) to HLG values. Above the display's peak it is cut off.
    public static func hlgEncode(_ l: (Double, Double, Double)) -> (Double, Double, Double) {
        let nits = (max(l.0, 0) * referenceWhiteNits, max(l.1, 0) * referenceWhiteNits, max(l.2, 0) * referenceWhiteNits)
        let yd = luma(nits)
        guard yd > 0 else { return (0, 0, 0) }
        let ys = pow(yd / hlgDisplayPeakNits, 1 / hlgGamma)
        let k = hlgDisplayPeakNits * pow(ys, hlgGamma - 1)
        func one(_ x: Double) -> Double { hlgOETF(min(x / k, 1)) }
        return (one(nits.0), one(nits.1), one(nits.2))
    }

    /// PQ values to linear light relative to reference white.
    public static func pqDecode(_ v: (Double, Double, Double)) -> (Double, Double, Double) {
        (pqDecode(v.0) / referenceWhiteNits, pqDecode(v.1) / referenceWhiteNits, pqDecode(v.2) / referenceWhiteNits)
    }

    /// Linear light relative to reference white to PQ values.
    public static func pqEncode(_ l: (Double, Double, Double)) -> (Double, Double, Double) {
        (pqEncode(nits: l.0 * referenceWhiteNits), pqEncode(nits: l.1 * referenceWhiteNits),
         pqEncode(nits: l.2 * referenceWhiteNits))
    }

    /// The brightest a transfer function's pictures get, relative to reference white (HLG on its 1000-nit display).
    public static func peak(_ transfer: TransferFunction) -> Double {
        switch transfer {
        case .sdr: return 1
        case .hlg: return hlgDisplayPeakNits / referenceWhiteNits
        case .pq: return 10_000 / referenceWhiteNits
        }
    }

    /// Grading in an HDR project (LUTs, curves and wheels are made for SDR): the part of a value up to reference
    /// white is graded, what is above it is added back unchanged, so SDR clips grade as in an SDR project and HDR
    /// highlights keep their light. `grade` works on 0…1.
    public static func gradeKeepingHighlights(_ x: Double, _ grade: (Double) -> Double) -> Double {
        let base = min(max(x, 0), 1)
        return grade(base) + max(x - 1, 0)
    }
}
