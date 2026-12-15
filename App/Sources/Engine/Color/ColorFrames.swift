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

    /// nil for a title or sound, or a file that can't be read.
    static func pixels(of clip: Clip, in project: Project, library: MediaLibrary, at time: Time,
                       color: ColorAdjustment) async -> FramePixels? {
        guard let item = project.mediaItem(clip.mediaID) else { return nil }
        let sourceTime = clip.sourceTime(at: time)
        var picture: CIImage?
        switch item.kind {
        case .video:
            let asset = library.entry(item.id)?.asset ?? AVURLAsset(url: library.url(item))
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: readSide, height: readSide)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            if let frame = try? await generator.image(at: sourceTime.cm).image { picture = CIImage(cgImage: frame) }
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
