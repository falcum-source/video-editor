#if DEBUG
import CoreImage
import CoreVideo
import EditorCore
import Foundation

/// Synthetic input and matching Vision-style buffers for the cutout UI test.
/// Only the detector is replaced. The review, alpha render and import are real.
enum SubjectStillDemo {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-demo")
        && ProcessInfo.processInfo.arguments.contains("-demoCutoutStill")
    static let name = "Shapes"
    static let width = 640, height = 360
    static let instances = IndexSet([2, 7])

    // Top-down coordinates. Use out-of-order labels so the menu must use
    // actual locations, and vertically asymmetric shapes to catch a y-flip.
    private static func label(x: Int, y: Int) -> UInt8 {
        let dx = x - 168, dy = y - 104
        if dx * dx + dy * dy <= 84 * 84 { return 7 }
        if abs(x - 472) + abs(y - 252) <= 96 { return 2 }
        return 0
    }

    static func image() throws -> CGImage {
        var rgba = [UInt8]()
        rgba.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let color: SampleMedia.RGB
                switch label(x: x, y: y) {
                case 7: color = (255, UInt8(170 - y / 2), 62)
                case 2: color = (42, UInt8(240 - abs(x - 472)), 237)
                default: color = (22, 30, UInt8(48 + y / 12))
                }
                rgba.append(color.r)
                rgba.append(color.g)
                rgba.append(color.b)
                rgba.append(255)
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw SubjectStillError.failed }
        return image
    }

    static func buffer(selecting subject: Int? = nil) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_OneComponent8,
                                  nil, &buffer) == kCVReturnSuccess, let buffer,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw SubjectStillError.failed }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let raw = CVPixelBufferGetBaseAddress(buffer) else { throw SubjectStillError.failed }
        let bytes = raw.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let id = label(x: x, y: y)
                if let subject { bytes[y * stride + x] = Int(id) == subject ? 255 : 0 }
                else { bytes[y * stride + x] = id }
            }
        }
        return buffer
    }

    static func makeProject(in store: ProjectStore) async throws -> Project {
        var project = try store.create(name: "Cutout demo")
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try StillRenderer.write(image(), format: .png, quality: 1, to: url)
        let item = try await library.importFile(at: url, name: name, moving: true)
        project.media.append(item)
        _ = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        try store.save(project)
        return project
    }
}
#endif
