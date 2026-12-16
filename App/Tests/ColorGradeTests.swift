import AVFoundation
import CoreGraphics
import CoreImage
import EditorCore
import ImageIO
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
        return try centerColor(image)
    }

    private func centerColor(_ image: CGImage) throws -> (r: Int, g: Int, b: Int) {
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

    @MainActor
    func testStillUsesOriginalWhilePlayerHasAProxy() async throws {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let settings = ProjectSettings(width: 640, height: 360, frameRate: .fps30)
        var project = try store.create(name: "Original", settings: settings)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let source = root.appendingPathComponent("red.mov")
        try await SampleMedia.makeVideo(at: source, width: 640, height: 360, seconds: 1,
                                        color: SampleMedia.demoRed, marker: false)
        let item = try await library.importFile(at: source)
        project.media = [item]
        try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        try store.save(project)

        // The proxy deliberately differs in colour, so even an upscaled proxy is caught.
        let size = try XCTUnwrap(library.url(item).resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let name = ProxyCacheKey.fileName(mediaID: item.id, fileName: item.fileName, byteCount: Int64(size))
        let folder = MediaManager.sharedCacheFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let proxy = folder.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: proxy) }
        try await SampleMedia.makeVideo(at: proxy, width: 320, height: 180, seconds: 1,
                                        color: SampleMedia.demoBlue, marker: false)
        let saved = ProxyMode.saved
        defer { ProxyMode.saved = saved }
        ProxyMode.saved = .always
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        await model.open()
        @MainActor func playingProxy() -> Bool {
            guard let composition = model.player.player.currentItem?.asset as? AVComposition else { return false }
            return composition.tracks.contains { track in
                track.mediaType == .video && track.segments.contains { $0.sourceURL?.lastPathComponent == name }
            }
        }
        let deadline = Date().addingTimeInterval(10)
        while !playingProxy(), Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(playingProxy())
        let url = try await model.exportStill(at: Time(seconds: 0.5), settings: StillExportSettings(format: .png))
        let png = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(png, 0, nil))
        XCTAssertEqual([image.width, image.height], [640, 360])
        let pixel = try centerColor(image)
        XCTAssertGreaterThan(pixel.r - pixel.b, 90, "The PNG should show the red original")
        XCTAssertTrue(playingProxy(), "Still export should leave the preview alone")
    }

    @MainActor
    func testStillExportsTheGradedPictureWhileTheMaskIsVisible() async throws {
        var (project, store, clip) = try await pictureProject()
        var key = HSLSecondary(hue: 180)
        key.showMask = true
        key.maskPreview = .whiteOnBlack
        key.brightness = 0.2
        try project.setGrade(ColorGrade(secondaries: [HSLSecondary(), key]), of: clip)
        let model = EditorModel(project: project, store: store)
        defer { model.close() }
        let url = try await model.exportStill(at: Time(seconds: 1), settings: StillExportSettings(format: .png))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let color = try centerColor(XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        XCTAssertGreaterThan(color.g - color.r, 80, "Expected teal instead of a monochrome mask")
        XCTAssertGreaterThan(color.g, 195, "The secondary brightness correction should still apply")
        XCTAssertEqual(model.project.clip(clip)?.color.grade.secondaries.last?.showMask, true)
    }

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
    func testDraggingMatchStrengthKeepsTheOtherLayerCached() throws {
        let a = LabStats(mean: [49, 18, -12], deviation: [25, 16, 11])
        let b = LabStats(mean: [67, -4, 20], deviation: [17, 26, 13])
        let fixed = ColorMatch(source: a, target: b)
        var moving = ColorMatch(source: b, target: a)
        let cache = CubeCache()
        let fixedCube = try XCTUnwrap(cache.cube(for: fixed))
        let initial = try XCTUnwrap(cache.cube(for: moving))
        for frame in 1...80 {
            moving.strength = Double(frame) / 81
            XCTAssertNotNil(cache.cube(for: moving))
            XCTAssertTrue(cache.cube(for: fixed) === fixedCube)
        }
        moving.strength = 1
        let reloaded = try XCTUnwrap(cache.cube(for: moving))
        XCTAssertFalse(reloaded === initial, "Cold entries should still be evicted")
        XCTAssertEqual(reloaded.data, initial.data)
    }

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

extension ColorGradeTests {
    private func displayPixel(_ image: CIImage, x: Int, y: Int) -> SIMD4<Float> {
        var pixel = SIMD4<Float>.zero
        Compositor.finalContext.render(image, toBitmap: &pixel, rowBytes: 16,
                                       bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                       format: .RGBAf, colorSpace: ColorGradeRenderer.gradeSpace)
        return pixel
    }

    private func patch(_ rgb: SIMD3<Double>, in rect: CGRect, alpha: CGFloat = 1) throws -> CIImage {
        let color = try XCTUnwrap(CIColor(red: rgb.x, green: rgb.y, blue: rgb.z, alpha: alpha,
                                          colorSpace: ColorGradeRenderer.gradeSpace))
        return CIImage(color: color).cropped(to: rect)
    }

    func testEveryStackDepthUsesPreviousCorrectionsToSelectTheNextKey() throws {
        let rgb = SIMD3(0.65, 0.2, 0.2)
        let input = try patch(rgb, in: CGRect(x: -8, y: 20, width: 16, height: 8), alpha: 0.5)
        var grade = ColorGrade()
        for i in 0...ColorGrade.maxSecondaries {
            let color = ColorAdjustment(grade: grade)
            let actual = displayPixel(ColorGradeRenderer.apply(input, color, sourceTime: .zero), x: -2, y: 24)
            let expected = grade.applyAfterLook(rgb) * 0.5
            for c in 0..<3 { XCTAssertEqual(Double(actual[c]), expected[c], accuracy: 0.008, "Depth \(i)") }
            XCTAssertEqual(actual.w, 0.5, accuracy: 0.001)
            guard i < ColorGrade.maxSecondaries else { break }
            var turn = HSLSecondary(hue: Double((i % 3) * 120))
            turn.hueShift = 120
            grade.secondaries.append(turn)
        }
    }

    func testEachStackedKeyBlursItsOwnSelection() throws {
        let frame = CGRect(x: -64, y: -80, width: 128, height: 200)
        let left = try patch(SIMD3(0.8, 0.1, 0.1), in: CGRect(x: -64, y: -80, width: 64, height: 200))
        let right = try patch(SIMD3(0.1, 0.1, 0.8), in: frame)
        let input = left.composited(over: right)
        func mask(_ firstBlur: Double, _ secondBlur: Double) -> CIImage {
            var turn = HSLSecondary(hue: 0)
            turn.hueShift = 120
            turn.blur = firstBlur
            var green = HSLSecondary(hue: 120, hueRange: 15, hueSoftness: 5)
            green.showMask = true
            green.maskPreview = .whiteOnBlack
            green.blur = secondBlur
            let color = ColorAdjustment(grade: ColorGrade(secondaries: [turn, green]))
            return ColorGradeRenderer.apply(input, color, sourceTime: .zero)
        }
        // Red turns green. A soft first mask leaves an orange edge that the green key excludes.
        XCTAssertGreaterThan(displayPixel(mask(0, 0), x: -1, y: 0).x, 0.95)
        XCTAssertLessThan(displayPixel(mask(0.5, 0), x: -1, y: 0).x, 0.05)
        let softened = mask(0.5, 1)
        XCTAssertEqual(softened.extent, frame)
        let edge = displayPixel(softened, x: -1, y: 0)
        XCTAssertGreaterThan(edge.x, 0.08)
        XCTAssertLessThan(edge.x, 0.8)
        XCTAssertEqual(edge.x, edge.y, accuracy: 0.01)
        XCTAssertEqual(edge.w, 1, accuracy: 0.001)
    }

    func testColorCurvesMatchCoreAcrossRedAndPreserveCoverage() throws {
        let turn = HueCurve(points: [CurvePoint(0, 1.18), CurvePoint(0.45, 0.86)])
        let lift = HueCurve(points: [CurvePoint(0.2, 0.8), CurvePoint(0.76, 1.3)])
        let byLuma = LevelCurve(points: [CurvePoint(0, 0.5), CurvePoint(1, 1.1)])
        let bySat = LevelCurve(points: [CurvePoint(0, 1.6), CurvePoint(1, 0.65)])
        let combined = ColorCurves(
            red: ToneCurve(points: [CurvePoint(0, 0.1), CurvePoint(1, 0.85)]),
            hueVsSaturation: HueCurve(points: [CurvePoint(0, 0.7), CurvePoint(0.5, 1.1)]),
            hueVsHue: turn, hueVsLuma: lift, lumaVsSaturation: byLuma, saturationVsSaturation: bySat
        )
        let cases = [ColorCurves(hueVsHue: turn), ColorCurves(hueVsLuma: lift),
                     ColorCurves(lumaVsSaturation: byLuma), ColorCurves(saturationVsSaturation: bySat), combined]
        for rgb in [SIMD3(0.65, 0.25, 0.254), SIMD3(0.65, 0.254, 0.25), SIMD3(0.31, 0.52, 0.58),
                    SIMD3(0.61, 0.61, 0.61)] {
            let input = try patch(rgb, in: CGRect(x: -8, y: 20, width: 16, height: 8), alpha: 0.5)
            for curves in cases {
                let color = ColorAdjustment(grade: ColorGrade(curves: curves))
                let drawn = ColorGradeRenderer.apply(input, color, sourceTime: .zero)
                let actual = displayPixel(drawn, x: -2, y: 24)
                let expected = curves.apply(rgb) * 0.5
                for i in 0..<3 {
                    XCTAssertEqual(Double(actual[i]), expected[i], accuracy: 0.006, "\(rgb), \(curves)")
                }
                XCTAssertEqual(actual.w, 0.5, accuracy: 0.001)
            }
        }
    }

    func testToneAndCreativeAcrossLookMatchCore() throws {
        let tone = ColorTone(highlights: -0.6, shadows: 0.7, whites: -0.3, blacks: 0.4)
        let creative = CreativeLook(vibrance: 0.7, fadedFilm: 0.3, shadowTintHue: 32, shadowTintAmount: 0.8,
                                    highlightTintHue: 231, highlightTintAmount: 0.6, tintBalance: -0.2)
        let grade = ColorGrade(tone: tone, creative: creative)
        let table = BuiltInLook.blackAndWhite.cube()
        let colors = [SIMD3(0.08, 0.1, 0.14), SIMD3(0.55, 0.5, 0.32), SIMD3(0.95, 0.87, 0.72)]
        for rgb in colors {
            let input = try patch(rgb, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            for k in [0.0, 0.45, 1.0] {
                let color = ColorAdjustment(lut: .builtIn(.blackAndWhite, intensity: k), grade: grade)
                let drawn = ColorGradeRenderer.apply(input, color, sourceTime: .zero)
                let actual = displayPixel(drawn, x: 4, y: 4)
                let expected = color.applyGrade(rgb, lut: table)
                for i in 0..<3 { XCTAssertEqual(Double(actual[i]), expected[i], accuracy: 0.01) }
            }
        }
    }

    func testVignetteUsesTranslatedExtentAndPreservesAlpha() throws {
        let rect = CGRect(x: -15, y: 20, width: 100, height: 60)
        let rgb = SIMD3(0.3, 0.4, 0.5)
        let input = try patch(rgb, in: rect, alpha: 0.5)
        for roundness in [-1.0, 0, 1] {
            for amount in [-0.8, 0.7] {
                let vignette = GradeVignette(amount: amount, midpoint: 0.4, roundness: roundness, feather: 0.7)
                let color = ColorAdjustment(grade: ColorGrade(vignette: vignette))
                let output = ColorGradeRenderer.apply(input, color, sourceTime: .zero)
                XCTAssertEqual(output.extent, rect)
                for (x, y) in [(35, 50), (54, 62), (80, 70)] {
                    let actual = displayPixel(output, x: x, y: y)
                    let expected = vignette.apply(rgb, x: (Double(x) + 0.5 - 35) / 100,
                                                  y: (Double(y) + 0.5 - 50) / 60, aspect: 100.0 / 60)
                    XCTAssertEqual(actual.w, 0.5, accuracy: 0.005)
                    for i in 0..<3 { XCTAssertEqual(Double(actual[i]), expected[i] * 0.5, accuracy: 0.01) }
                }
            }
        }
    }

    func testCreativeDetailSharpensOrSoftensWithoutChangingFrameBorders() throws {
        let rect = CGRect(x: 0, y: 0, width: 16, height: 8)
        let left = try patch(SIMD3(repeating: 0.3), in: rect)
        let right = try patch(SIMD3(repeating: 0.7), in: CGRect(x: 8, y: 0, width: 8, height: 8))
        let input = right.composited(over: left)
        for amount in [-1.0, 1.0] {
            let color = ColorAdjustment(grade: ColorGrade(creative: CreativeLook(sharpen: amount)))
            let output = ColorGradeRenderer.apply(input, color, sourceTime: .zero)
            XCTAssertEqual(output.extent, rect)
            XCTAssertEqual(displayPixel(output, x: 7, y: 4).x, Float(0.3 - amount * 0.05), accuracy: 0.01)
            XCTAssertEqual(displayPixel(output, x: 8, y: 4).x, Float(0.7 + amount * 0.05), accuracy: 0.01)
            XCTAssertEqual(displayPixel(output, x: 0, y: 0).x, 0.3, accuracy: 0.01)
        }
    }

    func testLUTCacheIgnoresCaseAndIntensityAndEvictsOnRemoval() throws {
        let library = LUTLibrary()
        library.projectsRoot = nil
        let folder = root.appendingPathComponent("LUTs")
        let file = root.appendingPathComponent("green.cube")
        try ("LUT_3D_SIZE 2\n" + String(repeating: "0 1 0\n", count: 8)).write(to: file, atomically: true, encoding: .utf8)
        let item = try library.importFile(at: file, into: folder)
        let alias = LUTReference(id: item.id.uuidString.lowercased(), name: "Other", intensity: 0.25)
        let cube = try XCTUnwrap(library.cube(for: item.reference))
        XCTAssertTrue(cube === library.cube(for: alias))
        try library.remove(item.id, from: folder)
        XCTAssertNil(library.cube(for: alias))
    }
}

extension ColorGradeTests {
    func testDisabledSectionsLeaveThePictureAndIndependentLookAlone() throws {
        let input = try patch(SIMD3(0.15, 0.55, 0.35), in: CGRect(x: 0, y: 0, width: 16, height: 8))
        var grade = ColorGrade(gain: ColorWheel(luma: -1), secondary: HSLSecondary(hue: 140),
                               tone: ColorTone(shadows: 1), creative: CreativeLook(fadedFilm: 1, sharpen: 1),
                               vignette: GradeVignette(amount: -1), off: GradeSection.allCases)
        grade.curves.red = ToneCurve(points: [CurvePoint(0, 1), CurvePoint(1, 1)])
        grade.secondary?.brightness = 0.3
        var color = ColorAdjustment(grade: grade)
        for hdr in [false, true] {
            XCTAssertTrue(ColorGradeRenderer.apply(input, color, sourceTime: .zero, keepHighlights: hdr) === input)
        }
        color.lut = .builtIn(.blackAndWhite)
        let rendered = ColorGradeRenderer.apply(input, color, sourceTime: .zero)
        let expected = ColorGradeRenderer.apply(input, ColorAdjustment(lut: color.lut), sourceTime: .zero)
        let pixel = displayPixel(rendered, x: 0, y: 0)
        XCTAssertEqual(pixel, displayPixel(expected, x: 0, y: 0))
        XCTAssertGreaterThan(pixel.x, 0.25)
        XCTAssertEqual(pixel.x, pixel.y, accuracy: 0.01)
        XCTAssertEqual(color.grade.gain.luma, -1)
    }

    func testDetailFollowsGammaAndPrecedesVignette() throws {
        let left = try patch(SIMD3(repeating: 0.3), in: CGRect(x: 0, y: 0, width: 16, height: 8))
        let right = try patch(SIMD3(repeating: 0.7), in: CGRect(x: 8, y: 0, width: 8, height: 8))
        let input = right.composited(over: left)
        var color = ColorAdjustment(grade: ColorGrade(gamma: ColorWheel(luma: -1), creative: CreativeLook(sharpen: 1)))
        // Squaring then sharpening gives 0.09 + (0.09 - 0.49)/8. The reverse gives 0.0625.
        let detail = ColorGradeRenderer.apply(input, color, sourceTime: .zero)
        XCTAssertEqual(displayPixel(detail, x: 7, y: 4).x, 0.04, accuracy: 0.008)
        color.grade.off = [.creative]
        let squared = ColorGradeRenderer.apply(input, color, sourceTime: .zero)
        XCTAssertEqual(displayPixel(squared, x: 7, y: 4).x, 0.09, accuracy: 0.008)
        color.grade.off = []
        let vignette = GradeVignette(amount: 0.8, midpoint: 0, roundness: 1, feather: 0.5)
        color.grade.vignette = vignette
        let drawn = ColorGradeRenderer.apply(input, color, sourceTime: .zero)
        let expected = vignette.apply(SIMD3(repeating: 0.04), x: -0.5 / 16, y: 0.5 / 8, aspect: 2)
        XCTAssertEqual(Double(displayPixel(drawn, x: 7, y: 4).x), expected.x, accuracy: 0.009)
    }
}

extension ColorGradeTests {
    func testAnimatedBasicAndGradeMatchTheirResolvedFrames() throws {
        let image = try patch(SIMD3(0.18, 0.41, 0.32), in: CGRect(x: 0, y: 0, width: 32, height: 18))
        var animated = ColorAdjustment()
        for parameter in ColorParameter.allCases {
            let initial = parameter.value(in: animated)
            let target = initial == 1 ? 0.65 : 0.35
            animated.keyframes[parameter] = [Keyframe(time: .zero, value: initial),
                                             Keyframe(time: Time(seconds: 2), value: target)]
        }
        for time in [Time.zero, Time(seconds: 1), Time(seconds: 2)] {
            let expected = Compositor.adjust(image, animated.at(time))
            let actual = Compositor.adjust(image, animated, sourceTime: time)
            for x in [0, 16, 25] {
                let a = displayPixel(actual, x: x, y: 9)
                let b = displayPixel(expected, x: x, y: 9)
                for channel in 0..<4 { XCTAssertEqual(a[channel], b[channel], accuracy: 0.003) }
            }
        }
        let first = displayPixel(Compositor.adjust(image, animated), x: 16, y: 9)
        let last = displayPixel(Compositor.adjust(image, animated, sourceTime: Time(seconds: 2)), x: 16, y: 9)
        XCTAssertGreaterThan(abs(first.x - last.x), 0.02)
    }

    func testReverseColourPassthroughUsesSourceTimeAndSectionBypass() {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 5), duration: Time(seconds: 2),
                        sourceStart: Time(seconds: 1), speed: 2)
        clip.reversed = true
        let keys = [Keyframe(time: Time(seconds: 3), value: 0), Keyframe(time: Time(seconds: 5), value: 1)]
        func instruction(_ clip: Clip, nested: Bool = false) -> FrameInstruction {
            let base = FrameLayer(source: .track(1, orientation: .up), clip: clip)
            let host = Clip(mediaID: UUID(), start: clip.start, duration: clip.duration)
            let layer = nested ? FrameLayer(source: .nested([base]), clip: host) : base
            return FrameInstruction(timeRange: clip.range.cm, layers: [layer], frame: FrameRate.fps30.frame,
                                    filler: kCMPersistentTrackID_Invalid)
        }
        XCTAssertFalse(instruction(clip).containsTweening)
        clip.color.keyframes[.exposure] = keys
        XCTAssertTrue(instruction(clip, nested: true).containsTweening)
        XCTAssertNil(Compositor.plainLayer(instruction(clip), at: clip.start))
        XCTAssertNotNil(Compositor.plainLayer(instruction(clip), at: Time(seconds: 6)))
        clip.color.keyframes = [.vibrance: keys]
        XCTAssertNil(Compositor.plainLayer(instruction(clip), at: clip.start))
        clip.color.grade.off = [.creative]
        XCTAssertNotNil(Compositor.plainLayer(instruction(clip), at: clip.start))
        clip.color.keyframes[.exposure] = keys
        XCTAssertNil(Compositor.plainLayer(instruction(clip), at: clip.start))
    }

    func testAnimatedStillChangesColourAndInvalidatesCachedFrames() async throws {
        var (project, store, id) = try await pictureProject()
        let settings = RenderCacheSettings(width: 640, height: 360, salt: "color-test")
        func hashes(_ project: Project) -> [String] {
            RenderCachePlan.units(project, settings: settings).map(\.hash)
        }
        try project.setColorKeyframing(.saturation, true, of: id, at: .zero)
        let initial = hashes(project)
        XCTAssertFalse(initial.isEmpty)
        try project.setColorValue(.saturation, 0, of: id, at: Time(seconds: 1))
        XCTAssertNotEqual(initial, hashes(project))
        let greyHashes = hashes(project)
        let grey = try await middle(project, store)
        XCTAssertLessThan(abs(grey.g - grey.r), 6)
        try project.setColorValue(.saturation, 1, of: id, at: Time(seconds: 1))
        XCTAssertNotEqual(greyHashes, hashes(project))
        let teal = try await middle(project, store)
        XCTAssertGreaterThan(teal.g - teal.r, 80)
    }
}
