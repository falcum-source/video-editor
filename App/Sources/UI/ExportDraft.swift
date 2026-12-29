import EditorCore
import Foundation

// Keep partial input out of ExportSettings so clearing a field never silently exports its previous value.
struct ExportDraft {
    var dynamicRange: ExportDynamicRange
    var loudness: LoudnessTarget?
    var capEnabled: Bool
    var capMB: String
    var lowerResolution: Bool
    var codec: ExportCodec
    var resolution: ExportResolution?
    var width: String
    var height: String
    var frameRate: ExportFrameRate
    var quality: ExportQuality?
    var mbps = "10"
    var keyframeInterval: Double
    var audio: ExportAudio
    var fileType: ExportFileType

    init(_ settings: ExportSettings = ExportSettings(), project: ProjectSettings) {
        dynamicRange = settings.dynamicRange
        loudness = settings.loudnessTarget
        capEnabled = settings.sizeTarget != nil
        capMB = settings.sizeTarget.map { String(Double($0.bytes) / 1_000_000) } ?? "10"
        lowerResolution = settings.sizeTarget?.lowerResolutionIfNeeded ?? true
        codec = settings.codec
        let size = settings.resolution.size(projectWidth: project.width, projectHeight: project.height)
        width = String(size.width)
        height = String(size.height)
        if case .custom = settings.resolution { resolution = nil } else { resolution = settings.resolution }
        frameRate = settings.frameRate
        switch settings.bitrate {
        case .auto(let value): quality = value
        case .custom(let value):
            quality = nil
            mbps = String(value)
        }
        keyframeInterval = settings.keyframeInterval
        audio = settings.audio
        fileType = settings.fileType
    }

    var needsMOV: Bool { !codec.fitsMP4 || audio == .pcm }

    /// The writer can only get sound from an audio file or a video with sound,
    /// including inside compounds. Keep the usual estimate if either is possible.
    static func hasAudioSource(in project: Project) -> Bool {
        project.media.contains { $0.kind == .audio || $0.hasAudio }
    }

    /// Resolve file type and the size target's picture budget before adjusting the summary.
    static func output(_ settings: ExportSettings, for project: Project) throws -> ResolvedExport {
        var video = try settings.resolved(for: project)
        if !hasAudioSource(in: project) { video.audio = .none }
        return video
    }

    enum InputError: LocalizedError {
        case dimensions, bitrate, size

        var errorDescription: String? {
            switch self {
            case .size: return "Enter a positive file size in MB."
            case .dimensions: return "Enter even pixel dimensions between 16 and 8192."
            case .bitrate: return "Enter a bitrate between 0.5 and 500 Mbps."
            }
        }
    }

    func settings(range: ExportRange = .whole) throws -> ExportSettings {
        let size: ExportResolution
        if let resolution {
            size = resolution
        } else {
            let limits = ExportResolution.minSide...ExportResolution.maxSide
            guard let w = Int(width), let h = Int(height), limits.contains(w), limits.contains(h),
                  w.isMultiple(of: 2), h.isMultiple(of: 2) else { throw InputError.dimensions }
            size = .custom(width: w, height: h)
        }

        let bitrate: ExportBitrate
        if let quality {
            bitrate = .auto(quality)
        } else if codec.hasBitrate {
            guard let value = Double(mbps.replacingOccurrences(of: ",", with: ".")),
                  ExportBitrate.mbpsRange.contains(value) else { throw InputError.bitrate }
            bitrate = .custom(mbps: value)
        } else {
            bitrate = .auto(.best)
        }
        var target: ExportSizeTarget?
        if capEnabled && codec.hasBitrate {
            guard let mb = Double(capMB.replacingOccurrences(of: ",", with: ".")),
                  mb.isFinite, mb >= 0.000001, mb * 1_000_000 < Double(Int64.max) else { throw InputError.size }
            target = .megabytes(mb, lowerResolutionIfNeeded: lowerResolution)
        }
        return ExportSettings(codec: codec, resolution: size, frameRate: frameRate, bitrate: bitrate,
                              keyframeInterval: keyframeInterval, audio: audio, range: range,
                              fileType: needsMOV ? .mov : fileType, loudnessTarget: audio == .none ? nil : loudness,
                              dynamicRange: dynamicRange, sizeTarget: target)
    }
}
