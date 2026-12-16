import AVFoundation
import CoreGraphics
import CoreVideo
import EditorCore
import ImageIO
import UniformTypeIdentifiers

/// Media made by the app itself: the black video under every timeline, and a small project for screenshots and
/// tests (the simulator on the build machine has no videos of its own).
enum SampleMedia {
    typealias RGB = (r: UInt8, g: UInt8, b: UInt8)

    enum Failure: Error { case badSize, cannotWrite }

    // The demo project's colours. Not fully saturated: those survive H.264 and the colour conversions best.
    static let demoRed: RGB = (200, 40, 40)
    static let demoGreen: RGB = (40, 180, 40)
    static let demoBlue: RGB = (40, 40, 200)
    static let demoYellow: RGB = (230, 210, 40)

    /// Writes an H.264 video of one colour. With `marker`, a white square (a quarter of the height) runs along the
    /// TOP edge from left to right once over its length, so the middle and the bottom always show the plain colour.
    static func makeVideo(at url: URL, width: Int, height: Int, seconds: Double, fps: Int32 = 30,
                          color: RGB, marker: Bool = true) async throws {
        let side = min(width, max(1, height / 4))
        try await writeVideo(at: url, width: width, height: height, seconds: seconds, fps: fps) { buffer, index, frames in
            var square: Range<Int>?
            if marker {
                let progress = frames > 1 ? Double(index) / Double(frames - 1) : 0
                let left = Int((Double(width - side) * progress).rounded())
                square = left..<(left + side)
            }
            return fill(buffer, color: color, square: square, squareRows: side)
        }
    }

    /// The callback paints a pooled BGRA frame and must not retain the buffer.
    static func writeVideo(at url: URL, width: Int, height: Int, seconds: Double, fps: Int32,
                           draw: @Sendable (CVPixelBuffer, Int, Int) -> Bool) async throws {
        guard width > 0, height > 0, seconds > 0, fps > 0 else { throw Failure.badSize }
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension.lowercased() == "mp4" ? .mp4 : .mov)
        // Said outright, so the colours read back are the colours written whatever the frame size.
        let colors: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colors,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
                                                           sourcePixelBufferAttributes: attributes)
        guard writer.canAdd(input) else { throw Failure.cannotWrite }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure.cannotWrite }
        writer.startSession(atSourceTime: .zero)

        do {
            let frames = max(1, Int((seconds * Double(fps)).rounded()))
            for index in 0..<frames {
                while !input.isReadyForMoreMediaData {
                    if writer.status != .writing { throw writer.error ?? Failure.cannotWrite }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                // The pool only exists once the session has started.
                guard let pool = adaptor.pixelBufferPool else { throw writer.error ?? Failure.cannotWrite }
                var made: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let buffer = made else {
                    throw Failure.cannotWrite
                }
                guard draw(buffer, index, frames) else { throw Failure.cannotWrite }
                let at = CMTime(value: CMTimeValue(index), timescale: fps)
                guard adaptor.append(buffer, withPresentationTime: at) else {
                    throw writer.error ?? Failure.cannotWrite
                }
            }
            input.markAsFinished()
            // Without this the last frame would have no length and the file would be a frame short.
            writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 60000))
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                writer.finishWriting { done.resume() }
            }
            guard writer.status == .completed else { throw writer.error ?? Failure.cannotWrite }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Paints a BGRA buffer in one colour, with a white square in its top rows if asked. False if it can't be
    /// written to.
    private static func fill(_ buffer: CVPixelBuffer, color: RGB, square: Range<Int>?, squareRows: Int) -> Bool {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        // A row can be longer than its pixels (padding at the end).
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return false }

        var plain = [UInt8](repeating: 0, count: width * 4)
        for x in 0..<width {
            plain[x * 4] = color.b
            plain[x * 4 + 1] = color.g
            plain[x * 4 + 2] = color.r
            plain[x * 4 + 3] = 255
        }
        var marked = plain
        if let square = square {
            for x in square.clamped(to: 0..<width) {
                marked[x * 4] = 255
                marked[x * 4 + 1] = 255
                marked[x * 4 + 2] = 255
            }
        }
        let markedRows = square == nil ? 0 : min(squareRows, height)
        plain.withUnsafeBytes { plainBytes in
            marked.withUnsafeBytes { markedBytes in
                for y in 0..<height {
                    let row = y < markedRows ? markedBytes : plainBytes
                    if let from = row.baseAddress {
                        (base + y * bytesPerRow).copyMemory(from: from, byteCount: width * 4)
                    }
                }
            }
        }
        return true
    }

    /// Writes a PNG of one colour.
    static func makeImage(at url: URL, width: Int, height: Int, color: RGB) throws {
        guard width > 0, height > 0 else { throw Failure.badSize }
        try? FileManager.default.removeItem(at: url)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw Failure.cannotWrite
        }
        context.setFillColor(red: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255, blue: CGFloat(color.b) / 255,
                             alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure.cannotWrite }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.cannotWrite }
    }

    /// Writes an .m4a (AAC) sine tone, mono 44.1 kHz.
    static func makeTone(at url: URL, seconds: Double, frequency: Double = 440) throws {
        guard seconds > 0 else { throw Failure.badSize }
        try? FileManager.default.removeItem(at: url)
        let sampleRate = 44100.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        // The file is only complete once the AVAudioFile is gone, which the pool makes sure of before returning.
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                       interleaved: false)
            let chunk = 16384
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                frameCapacity: AVAudioFrameCount(chunk)) else {
                throw Failure.cannotWrite
            }
            let total = max(1, Int((seconds * sampleRate).rounded()))
            // A short fade at both ends, so the tone doesn't start and stop with a click.
            let fade = min(total / 2, 441)
            var written = 0
            while written < total {
                let count = min(chunk, total - written)
                guard let samples = buffer.floatChannelData?[0] else { throw Failure.cannotWrite }
                for i in 0..<count {
                    let n = written + i
                    var gain = 0.5
                    if fade > 0 {
                        gain *= min(1, Double(min(n, total - 1 - n)) / Double(fade))
                    }
                    samples[i] = Float(gain * sin(2 * Double.pi * frequency * Double(n) / sampleRate))
                }
                buffer.frameLength = AVAudioFrameCount(count)
                try file.write(from: buffer)
                written += count
            }
        }
    }

    /// The black video (ten seconds, 128×128, 1 frame a second) the timeline builder repeats under everything.
    /// Made once and kept in the Caches folder. Concurrent callers share the same read.
    static func filler() async -> MediaLibrary.Loaded? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return await fillers.open(in: caches)
    }

    private static let fillers = FillerStore()

    /// Two windows opening together must never remove a file that the other just put in a composition.
    actor FillerStore {
        private var pending: [URL: Task<MediaLibrary.Loaded?, Never>] = [:]

        func open(in caches: URL) async -> MediaLibrary.Loaded? {
            if let active = pending[caches] { return await active.value }
            let job = Task { await SampleMedia.openFiller(in: caches) }
            pending[caches] = job
            defer { pending[caches] = nil }
            return await job.value
        }
    }

    private static func openFiller(in caches: URL) async -> MediaLibrary.Loaded? {
        let url = caches.appendingPathComponent("filler-black-1.mp4")
        if FileManager.default.fileExists(atPath: url.path) {
            if let kept = await MediaLibrary.open(url), kept.video != nil { return kept }
            // Only remove a broken cache entry. A concurrent writer wins the move below.
            try? FileManager.default.removeItem(at: url)
        }
        // Written under another name and then moved, so a half-written file is never taken for the real one.
        let draft = caches.appendingPathComponent("filler-" + UUID().uuidString + ".mp4")
        do {
            try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
            try await makeVideo(at: draft, width: 128, height: 128, seconds: 10, fps: 1, color: (0, 0, 0),
                                marker: false)
            try FileManager.default.moveItem(at: draft, to: url)
        } catch {
            // If it was made somewhere else in the meantime, the file is there all the same: tried below.
            try? FileManager.default.removeItem(at: draft)
        }
        guard let made = await MediaLibrary.open(url), made.video != nil else { return nil }
        return made
    }

    #if DEBUG
    /// Two alternating tones in one stereo track. This exercises channel
    /// selection without using a microphone, speech access or personal media.
    private static func stereoMicDemo(_ folder: URL, library: MediaLibrary) async throws -> MediaItem {
        let url = folder.appendingPathComponent("Interview.m4a")
        try autoreleasepool {
            let rate = 44100
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                           AVSampleRateKey: Double(rate), AVNumberOfChannelsKey: 2]
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                       interleaved: false)
            guard file.processingFormat.channelCount == 2,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate)),
                  let channels = buffer.floatChannelData else { throw Failure.cannotWrite }
            buffer.frameLength = AVAudioFrameCount(rate)
            for second in 0..<9 {
                let side = second % 2
                let frequency = side == 0 ? 440.0 : 660.0
                for i in 0..<rate {
                    channels[side][i] = Float(0.25 * sin(2 * Double.pi * frequency * Double(i) / Double(rate)))
                    channels[1 - side][i] = 0
                }
                try file.write(from: buffer)
            }
        }
        var item = try await library.importFile(at: url, name: "Stereo interview")
        guard item.audioStreams?.count == 1, item.audioStream(0)?.channels == 2 else { throw Failure.cannotWrite }
        item.audioStreams?[0].name = "Interview mics"
        return item
    }

    /// The UI test exercises actual source tracks without recording or requesting speech access.
    private static func microphoneDemo(_ first: URL, library: MediaLibrary) async throws -> MediaItem {
        let folder = first.deletingLastPathComponent()
        let second = folder.appendingPathComponent("Guest.m4a")
        try makeTone(at: second, seconds: 9, frequency: 660)
        let composition = AVMutableComposition()
        for url in [first, second] {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first,
                  let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw Failure.cannotWrite }
            let range = try await source.load(.timeRange)
            try target.insertTimeRange(range, of: source, at: .zero)
        }
        let movie = folder.appendingPathComponent("Interview.mov")
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { throw Failure.cannotWrite }
        session.outputURL = movie
        session.outputFileType = .mov
        await session.export()
        guard session.status == .completed else { throw Failure.cannotWrite }
        var media = try await library.importFile(at: movie, name: "Studio interview")
        guard media.audioStreams?.count == 2 else { throw Failure.cannotWrite }
        media.audioStreams?[0].name = "Host mic"
        media.audioStreams?[1].name = "Guest mic"
        return media
    }
    #endif

    #if DEBUG
    // Only the fixed RGB movies and 440 Hz tone can use these keys. Bump
    // their versions if timing, dimensions, marker or encoding changes.
    static func demoCacheDirectory(arguments: [String], environment: [String: String]) -> URL? {
        guard arguments.contains("-demo") || environment["XCTestConfigurationFilePath"]?.isEmpty == false else {
            return nil
        }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    }

    private static let demoCache = demoCacheDirectory(arguments: ProcessInfo.processInfo.arguments,
                                                       environment: ProcessInfo.processInfo.environment)

    /// Share only completed synthetic inputs. Every caller uses a private
    /// scratch file and a fresh import, including on a cache hit. Concurrent
    /// misses can each encode and publish one whole file atomically.
    static func demoInput(at file: URL, cache: URL?, name: String, library: MediaLibrary,
                          generate: () async throws -> Void) async throws -> MediaItem {
        try Task.checkCancellation()
        if let cache, let data = try? Data(contentsOf: cache), !data.isEmpty {
            try data.write(to: file)
            do {
                return try await library.importFile(at: file, name: name)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Rejected imports remove their project copy. Both writers
                // replace the scratch file. Never delete a concurrent winner.
                try Task.checkCancellation()
            }
        }
        try await generate()
        try Task.checkCancellation()
        let item = try await library.importFile(at: file, name: name)
        if let cache, let data = try? Data(contentsOf: file) {
            try? data.write(to: cache, options: .atomic)
        }
        return item
    }
    #endif

    private static func demoClip(at file: URL, name: String, color: RGB, library: MediaLibrary) async throws -> MediaItem {
        #if DEBUG
        let cache = demoCache?.appendingPathComponent("demo-v1-\(color.r)-\(color.g)-\(color.b).mp4")
        return try await demoInput(at: file, cache: cache, name: name, library: library) {
            try await makeVideo(at: file, width: 640, height: 360, seconds: 3, fps: 30, color: color)
        }
        #else
        try await makeVideo(at: file, width: 640, height: 360, seconds: 3, fps: 30, color: color)
        return try await library.importFile(at: file, name: name)
        #endif
    }

    /// A small project for screenshots and tests, saved in `store`: on V1 a red, a green and a blue clip of
    /// 3 s each (640×360, 30 fps) back to back from 0; a second video track with a yellow 400×400 picture from
    /// 2 s to 5 s at scale 0.5; a 9 s tone on A1. Project 1280×720 at 30 fps, named "Demo".
    static func makeDemoProject(in store: ProjectStore) async throws -> Project {
        #if DEBUG
        if SubjectStillDemo.enabled { return try await SubjectStillDemo.makeProject(in: store) }
        #endif
        let settings = ProjectSettings(width: 1280, height: 720, frameRate: .fps30)
        var project = try store.create(name: "Demo", settings: settings)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("demo-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        guard let v1 = project.videoTracks.first?.id, let a1 = project.audioTracks.first?.id else {
            throw Failure.cannotWrite
        }

        let clips: [(name: String, color: RGB)] = [("Red", demoRed), ("Green", demoGreen), ("Blue", demoBlue)]
        for (index, clip) in clips.enumerated() {
            let file = scratch.appendingPathComponent(clip.name + ".mp4")
            let item = try await demoClip(at: file, name: clip.name, color: clip.color, library: library)
            project.media.append(item)
            let start = Time(seconds: Double(index) * 3)
            let placed = try project.insert(media: item.id, inTrack: v1, at: start)
            // A file can read back a touch longer than asked; the clip is three seconds all the same.
            if placed.duration > Time(seconds: 3) {
                try project.trimEnd(placed.id, to: placed.start + Time(seconds: 3))
            }
        }

        let pictureFile = scratch.appendingPathComponent("Yellow.png")
        try makeImage(at: pictureFile, width: 400, height: 400, color: demoYellow)
        let picture = try await library.importFile(at: pictureFile, name: "Yellow")
        project.media.append(picture)
        let v2 = project.addTrack(.video)
        let overlay = try project.insert(media: picture.id, inTrack: v2, at: Time(seconds: 2))
        try project.trimEnd(overlay.id, to: Time(seconds: 5))
        try project.adjust(overlay.id) { $0.transform.scale = 0.5 }

        let toneFile = scratch.appendingPathComponent("Tone.m4a")
        let tone: MediaItem
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-demoStereoMics") {
            tone = try await stereoMicDemo(scratch, library: library)
        } else if ProcessInfo.processInfo.arguments.contains("-demoMicrophones") {
            try makeTone(at: toneFile, seconds: 9)
            tone = try await microphoneDemo(toneFile, library: library)
        } else {
            let cache = demoCache?.appendingPathComponent("demo-v1-440hz-9s.m4a")
            tone = try await demoInput(at: toneFile, cache: cache, name: "Tone", library: library) {
                try makeTone(at: toneFile, seconds: 9)
            }
        }
        #else
        try makeTone(at: toneFile, seconds: 9)
        tone = try await library.importFile(at: toneFile, name: "Tone")
        #endif
        project.media.append(tone)
        let sound = try project.insert(media: tone.id, inTrack: a1, at: .zero)
        if sound.duration > Time(seconds: 9) {
            try project.trimEnd(sound.id, to: Time(seconds: 9))
        }

        try store.save(project)
        return project
    }
}
