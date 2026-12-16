import AVFoundation
import CoreImage
import EditorCore
import Foundation
import Metal

/// A clip's own picture at a moment, with a colour applied, shrunk and read back as display values, for "Auto"
/// and "Match to". Effects, masks and placement are left out: only the colour matters here.
enum ColorFrames {
    static let context: CIContext = {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false]
        if let device = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: device, options: options) }
        return CIContext(options: options)
    }()

    /// The longest side the picture is read at before it is shrunk to `ScopeTap.width`.
    static let readSide: CGFloat = 512

    static func sampleTime(_ source: Time, duration: Time, reversed: Bool) -> Time {
        let tick = Time(flicks: 1)
        return max(.zero, min(duration - tick, reversed ? source - tick : source))
    }

    /// nil for a title or sound, or a file that can't be read.
    static func pixels(of clip: Clip, in project: Project, library: MediaLibrary, at time: Time,
                       color: ColorAdjustment) async -> FramePixels? {
        guard let item = project.mediaItem(clip.mediaID) else { return nil }
        let sourceTime = clip.sourceTime(at: time)
        var picture: CIImage?
        switch item.kind {
        case .video:
            let url = library.url(item)
            let loaded = library.entry(item.id)?.asset
            let asset = loaded.flatMap { $0.url.standardizedFileURL == url.standardizedFileURL ? $0 : nil }
                ?? AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: readSide, height: readSide)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            // A reverse copy displays [start, end) in the original as (start, end].
            // Read just inside that interval, even for variable-rate footage. Keep the
            // exact clip clock below for LUT keyframes, as the compositor does.
            let sample = sampleTime(sourceTime, duration: item.duration, reversed: clip.reversed && !clip.freeze)
            if let frame = try? await generator.image(at: sample.cm).image { picture = CIImage(cgImage: frame) }
        case .image:
            picture = StillCache.shared.image(library.url(item), maxSide: readSide)
        default:
            return nil
        }
        guard let picture else { return nil }
        let colored = Compositor.adjust(picture, color, sourceTime: sourceTime)
        return ScopeTap.shrink(colored, context: context, colorSpace: ColorGradeRenderer.gradeSpace)
    }
}

extension EditorModel {
    /// Display and sample the same thumbnail, even when a mask preview is active.
    @MainActor
    func secondaryFrame(of clip: Clip, at time: Time, before index: Int = 0) async -> (pixels: FramePixels, image: CGImage)? {
        let snapshot = project, path = timelinePath
        guard SecondarySample.accepts(index, in: clip.color.grade),
              let item = snapshot.mediaItem(clip.mediaID), snapshot.clip(clip.id) == clip else { return nil }
        let input = SecondarySample.input(clip.color, at: clip.sourceTime(at: time), before: index)
        guard let pixels = await ColorFrames.pixels(of: clip, in: snapshot, library: library, at: time, color: input),
              !Task.isCancelled, !isGone, selection == clip.id, timelinePath == path,
              project.mediaItem(clip.mediaID) == item, project.clip(clip.id) == clip,
              pixels.layout == .rgba,
              let provider = CGDataProvider(data: Data(pixels.bytes) as CFData),
              let image = CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: pixels.bytesPerRow, space: ColorGradeRenderer.gradeSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            return nil
        }
        return (pixels, image)
    }
}
