import AVFoundation
import CoreGraphics
import CoreImage
import EditorCore
import XCTest
@testable import Editor

/// Looks, the grade and scopes drawn by the real compositor on made-up media.
final class ColorGradeTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("color-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

    /// A 640×360 project with one teal picture on it, its store and the picture's clip id.
    private func pictureProject(_ color: SampleMedia.RGB = (40, 170, 170)) async throws -> (Project, ProjectStore, UUID) {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        var project = try store.create(name: "Colour", settings: ProjectSettings(width: 640, height: 360, frameRate: .fps30))
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let file = root.appendingPathComponent("picture.png")
        try SampleMedia.makeImage(at: file, width: 320, height: 180, color: color)
        let item = try await library.importFile(at: file, name: "Picture")
        project.media.append(item)
        let clip = try project.insert(media: item.id, inTrack: try XCTUnwrap(project.videoTracks.first).id, at: .zero)
        return (project, store, clip.id)
    }

    /// The colour in the middle of the frame at 1 s.
    private func middle(_ project: Project, _ store: ProjectStore) async throws -> (r: Int, g: Int, b: Int) {
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        await library.open(project.media)
        let filler = await SampleMedia.filler()
        let built = try XCTUnwrap(CompositionBuilder.build(project, library: library, filler: filler))
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try generator.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil)
        let patch = try XCTUnwrap(image.cropping(to: CGRect(x: image.width / 2 - 4, y: image.height / 2 - 4, width: 8, height: 8)))
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }

    // MARK: Tests

    func testBuiltInBlackAndWhiteMakesGrey() async throws {
        var (project, store, clip) = try await pictureProject()
        try project.setLUT(.builtIn(.blackAndWhite), of: clip)
        let c = try await middle(project, store)
        XCTAssertLessThan(abs(c.r - c.g), 6, "\(c)")
        XCTAssertLessThan(abs(c.g - c.b), 6, "\(c)")

        // At intensity 0 the look does nothing.
        try project.setLUTIntensity(0, of: clip, at: nil)
        let plain = try await middle(project, store)
        XCTAssertGreaterThan(plain.g - plain.r, 80, "\(plain)")
    }

    func testImportedLUTIsKeptWithTheProjectAndDrawn() async throws {
        var (project, store, clip) = try await pictureProject()
        // Every colour becomes red.
        let cube = root.appendingPathComponent("Red.cube")
        try ("TITLE \"All red\"\nLUT_3D_SIZE 2\n" + String(repeating: "1 0 0\n", count: 8)).write(to: cube, atomically: true, encoding: .utf8)
        let folder = LUTLibrary.folder(inProject: store.folder(project.id))
        let item = try LUTLibrary.shared.importFile(at: cube, into: folder)
        XCTAssertEqual(item.name, "All red")
        XCTAssertEqual(LUTLibrary.shared.list(in: folder).map(\.id), [item.id])
        try project.setLUT(item.reference, of: clip)
        let c = try await middle(project, store)
        XCTAssertGreaterThan(c.r, 200, "\(c)"); XCTAssertLessThan(c.g, 40, "\(c)"); XCTAssertLessThan(c.b, 40, "\(c)")

        // A duplicate of the project has the file too.
        try store.save(project)
        let copy = try store.duplicate(project.id)
        XCTAssertEqual(LUTLibrary.shared.list(in: LUTLibrary.folder(inProject: store.folder(copy.id))).map(\.id), [item.id])

        try LUTLibrary.shared.remove(item.id, from: folder)
        XCTAssertEqual(LUTLibrary.shared.list(in: folder), [])
    }

    func testLegacyLookIndexKeepsTheNamedEntry() throws {
        let folder = root.appendingPathComponent("LUTs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        let placeholder = LUTLibrary.Imported(id: id, name: "Look", size: 0, is3D: true)
        let named = LUTLibrary.Imported(id: id, name: "Sunset", size: 17, is3D: true)
        try Data().write(to: folder.appendingPathComponent(id.uuidString + ".cube"))
        try JSONEncoder().encode([placeholder, named]).write(to: folder.appendingPathComponent("index.json"))
        XCTAssertEqual(LUTLibrary.shared.list(in: folder), [named])
    }

    func testBadCubeFileSaysWhy() throws {
        let cube = root.appendingPathComponent("Bad.cube")
        try "LUT_3D_SIZE 2\n0 0 0\n".write(to: cube, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try LUTLibrary.shared.importFile(at: cube, into: root.appendingPathComponent("LUTs"))) { error in
            XCTAssertEqual(error.localizedDescription, "The table has 1 lines; its size needs 8.")
        }
    }

    func testGainAndCurves() async throws {
        var (project, store, clip) = try await pictureProject((128, 128, 128))
        var grade = ColorGrade()
        grade.gain = ColorWheel(luma: -1)
        try project.setGrade(grade, of: clip)
        let black = try await middle(project, store)
        XCTAssertLessThan(max(black.r, black.g, black.b), 10, "\(black)")

        grade = ColorGrade()
        grade.curves.red = ToneCurve(points: [CurvePoint(0, 1), CurvePoint(1, 1)])
        try project.setGrade(grade, of: clip)
        let red = try await middle(project, store)
        XCTAssertGreaterThan(red.r, 240, "\(red)")
        XCTAssertLessThan(abs(red.g - 128), 20, "\(red)")

        grade = ColorGrade()
        var secondary = HSLSecondary(hue: 0, hueRange: 180, hueSoftness: 0)
        secondary.saturationLow = 0
        secondary.saturationSoftness = 0
        secondary.brightness = 0.3
        grade.secondary = secondary
        try project.setGrade(grade, of: clip)
        let brighter = try await middle(project, store)
        XCTAssertGreaterThan(brighter.g, 170, "\(brighter)")
    }

    func testCachedCubeFilterIsSafeAcrossThreadsAndDrawsTheSame() throws {
        // An inverting look, used from many threads at once (as the compositor does).
        let cube = ColorCube(CubeLUT.generate(size: 17) { SIMD3(repeating: 1) - $0 })
        let input = CIImage(color: CIColor(red: 0.2, green: 0.6, blue: 0.9)).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        func pixel(_ image: CIImage) -> [Float] {
            var out = [Float](repeating: 0, count: 4)
            context.render(image, toBitmap: &out, rowBytes: 16, bounds: CGRect(x: 2, y: 2, width: 1, height: 1),
                           format: .RGBAf, colorSpace: nil)
            return out
        }
        let reference = pixel(input.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": cube.side,
                                                                              "inputCubeData": cube.data]))
        let results = JobState([[Float]](repeating: [], count: 32))
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 32) { i in
            let drawn = cube.apply(to: input)
            let value = pixel(drawn)
            lock.withLock { results.value[i] = value }
        }
        for value in results.value {
            XCTAssertEqual(value.count, 4)
            for (a, b) in zip(value, reference) { XCTAssertEqual(a, b, accuracy: 0.002) }
        }
        XCTAssertEqual(reference[0], 0.8, accuracy: 0.02)
    }

    func testScopesOfAFrame() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(frame)
        for y in 0..<36 {
            for x in 0..<64 {
                let p = base + y * row + x * 4
                // Blue, green, red, alpha: a red frame.
                p[0] = 0; p[1] = 0; p[2] = 255; p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(frame, [])
        let pixels = try XCTUnwrap(ScopeTap.shrink(frame, context: ColorFrames.context))
        XCTAssertEqual(pixels.width, 64)
        let scopes = ScopeTap.scopes(of: pixels, kinds: Set(ScopeKind.allCases))
        let histogram = try XCTUnwrap(scopes.analysis.histogram)
        XCTAssertEqual(histogram.red[255], UInt32(64 * 36))
        XCTAssertEqual(histogram.green[0], UInt32(64 * 36))
        XCTAssertNotNil(scopes.waveform); XCTAssertNotNil(scopes.parade)
        XCTAssertNotNil(scopes.vectorscope); XCTAssertNotNil(scopes.histogram)
        XCTAssertEqual(scopes.parade?.width, 64 * 3)
    }
}

extension ColorGradeTests {
    func testMatchStrengthGridPreservesReferenceCube() {
        var match = ColorMatch(source: LabStats(mean: [49, 18, -12], deviation: [25, 16, 11]),
                               target: LabStats(mean: [67, -4, 20], deviation: [17, 26, 13]))
        for lightness in [false, true] {
            match.matchesLightness = lightness
            let grid = ColorMatchGrid(match)
            for strength in [0.0, 0.21, 0.5, 0.83, 1] {
                match.strength = strength
                let expected = match.cube(size: 33).colorCubeData(side: 33)
                let data = expected.withUnsafeBufferPointer { Data(buffer: $0) }
                XCTAssertEqual(grid.data(strength: strength), data)
            }
        }
    }
}
