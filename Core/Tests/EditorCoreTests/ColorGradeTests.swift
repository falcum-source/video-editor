import XCTest
@testable import EditorCore

private func close(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ tolerance: Double = 1e-4,
                   file: StaticString = #filePath, line: UInt = #line) {
    for i in 0..<3 { XCTAssertEqual(a[i], b[i], accuracy: tolerance, "channel \(i)", file: file, line: line) }
}

final class CubeLUTTests: XCTestCase {
    let identity2 = """
    # Made by hand
    TITLE "Identity # two"
    LUT_3D_SIZE 2
    DOMAIN_MIN 0 0 0
    DOMAIN_MAX 1 1 1

    0 0 0
    1 0 0
    0 1 0
    1 1 0
    0 0 1
    1 0 1   # a comment after the numbers
    0 1 1
    1 1 1
    """

    func testReads3D() throws {
        let lut = try CubeLUT.parse(identity2)
        XCTAssertEqual(lut.kind, .threeD)
        XCTAssertEqual(lut.size, 2)
        XCTAssertEqual(lut.title, "Identity # two")
        XCTAssertEqual(lut.values.count, 24)
        close(lut.apply(SIMD3(0.25, 0.5, 0.75)), SIMD3(0.25, 0.5, 0.75))
        // Outside the domain: the nearest edge.
        close(lut.apply(SIMD3(-1, 2, 0.5)), SIMD3(0, 1, 0.5))
    }

    func testRedChangesFastest() throws {
        // Only the entry for red = 1, green = 0, blue = 0 is changed (to green).
        var text = "LUT_3D_SIZE 2\n"
        let entries = ["0 0 0", "0 1 0", "0 1 0", "1 1 0", "0 0 1", "1 0 1", "0 1 1", "1 1 1"]
        text += entries.joined(separator: "\r\n")
        let lut = try CubeLUT.parse(text)
        close(lut.apply(SIMD3(1, 0, 0)), SIMD3(0, 1, 0))
        close(lut.apply(SIMD3(0, 1, 0)), SIMD3(0, 1, 0))
    }

    func testReads1DWithDomainAndUnknownKeywords() throws {
        let text = """
        TITLE "Half"
        LUT_1D_SIZE 3
        LUT_IN_VIDEO_RANGE
        LUT_1D_INPUT_RANGE 0 2
        0 0 0
        0.5 0.5 0.5
        1 1 1
        """
        let lut = try CubeLUT.parse(text)
        XCTAssertEqual(lut.kind, .oneD)
        XCTAssertEqual(lut.domainMax, SIMD3(repeating: 2))
        close(lut.apply(SIMD3(1, 0.5, 2)), SIMD3(0.5, 0.25, 1))
    }

    func testReadableErrors() {
        func message(_ text: String) -> String {
            do { _ = try CubeLUT.parse(text); return "no error" } catch { return error.localizedDescription }
        }
        XCTAssertEqual(message("hello"), "This isn't a .cube file: it has no LUT_3D_SIZE or LUT_1D_SIZE.")
        XCTAssertTrue(message("0 0 0").contains("before LUT_3D_SIZE"))
        XCTAssertEqual(message("LUT_3D_SIZE 2\n0 0 0\n1 x 0"), "Line 3: \"x\" isn't a number.")
        XCTAssertEqual(message("LUT_3D_SIZE 2\n0 0"), "Line 2: Each line of the table needs 3 numbers (red, green, blue).")
        XCTAssertEqual(message("LUT_3D_SIZE 2\n0 0 0"), "The table has 1 lines; its size needs 8.")
        XCTAssertEqual(message("LUT_3D_SIZE 66"), "Line 1: LUT_3D_SIZE 66 isn't supported (2 to 65).")
        XCTAssertEqual(message("LUT_3D_SIZE 2\nLUT_1D_SIZE 2"), "Line 2: The table's size is given twice.")
        XCTAssertEqual(message("LUT_1D_SIZE 2\n0 0 0\n1 1 1\n1 1 1"), "Line 4: The table has more than the 2 lines its size says.")
        XCTAssertEqual(message("LUT_1D_SIZE 2\nDOMAIN_MIN 1 0 0\n0 0 0\n1 1 1"), "DOMAIN_MIN must be below DOMAIN_MAX in every channel.")
        XCTAssertEqual(message("LUT_1D_SIZE 2\n0 0 0\nTITLE \"x\"\n1 1 1"), "Line 3: TITLE comes after the table's numbers.")
        XCTAssertEqual(message("# only a comment"), "This isn't a .cube file: it has no LUT_3D_SIZE or LUT_1D_SIZE.")
        XCTAssertEqual(message("LUT_3D_SIZE 2\n0 0 nan\n"), "Line 2: \"nan\" isn't a number.")
    }

    func testSize65AndRoundTrip() throws {
        let look = BuiltInLook.tealOrange.cube(size: 65)
        XCTAssertEqual(look.values.count, 65 * 65 * 65 * 3)
        let read = try CubeLUT.parse(look.cubeText())
        XCTAssertEqual(read.size, 65)
        XCTAssertEqual(read.title, "Teal & orange")
        for i in stride(from: 0, to: look.values.count, by: 997) {
            XCTAssertEqual(read.values[i], look.values[i], accuracy: 1e-5)
        }
    }

    func testColorCubeData() throws {
        let lut = try CubeLUT.parse(identity2)
        let same = lut.colorCubeData(side: 2)
        XCTAssertEqual(same.count, 32)
        XCTAssertEqual(Array(same[4..<8]), [1, 0, 0, 1])
        // Another size is sampled: still the identity.
        let big = lut.colorCubeData(side: 3)
        XCTAssertEqual(big.count, 27 * 4)
        XCTAssertEqual(Array(big[4..<8]), [0.5, 0, 0, 1])
        // A 1D table becomes a cube.
        let oneD = try CubeLUT.parse("LUT_1D_SIZE 2\n0 0 0\n0.5 1 1")
        let cube = oneD.colorCubeData(side: 2)
        XCTAssertEqual(Array(cube[4..<8]), [0.5, 0, 0, 1])
    }
}

final class CurveTests: XCTestCase {
    func testIdentityCurves() {
        XCTAssertTrue(ToneCurve().isIdentity)
        XCTAssertTrue(ToneCurve(points: [CurvePoint(0, 0), CurvePoint(1, 1)]).isIdentity)
        XCTAssertEqual(ToneCurve().value(at: 0.3), 0.3)
        let baked = ToneCurve().baked(count: 5)
        XCTAssertEqual(baked, [0, 0.25, 0.5, 0.75, 1])
    }

    func testPassesThroughPointsAndNeverOvershoots() {
        let curve = ToneCurve(points: [CurvePoint(0, 0), CurvePoint(0.25, 0.1), CurvePoint(0.5, 0.5),
                                       CurvePoint(0.75, 0.9), CurvePoint(1, 1)])
        for p in curve.points { XCTAssertEqual(curve.value(at: p.x), p.y, accuracy: 1e-12) }
        // Monotone data gives a monotone curve.
        let values = curve.baked(count: 1024)
        for (a, b) in zip(values, values.dropFirst()) { XCTAssertLessThanOrEqual(a, b + 1e-12) }
        XCTAssertGreaterThanOrEqual(values.min()!, 0)
        XCTAssertLessThanOrEqual(values.max()!, 1)
    }

    func testPeakDoesNotOvershoot() {
        let curve = ToneCurve(points: [CurvePoint(0, 0), CurvePoint(0.5, 1), CurvePoint(1, 0)])
        for v in curve.baked(count: 257) { XCTAssertLessThanOrEqual(v, 1 + 1e-12); XCTAssertGreaterThanOrEqual(v, -1e-12) }
        XCTAssertEqual(curve.value(at: 0.5), 1, accuracy: 1e-12)
    }

    func testFlatBeyondEnds() {
        let curve = ToneCurve(points: [CurvePoint(0.2, 0.1), CurvePoint(0.8, 0.7)])
        XCTAssertEqual(curve.value(at: 0), 0.1)
        XCTAssertEqual(curve.value(at: 1), 0.7)
    }

    func testClampingTidiesPoints() {
        let curve = ToneCurve(points: [CurvePoint(0.9, 2), CurvePoint(.nan, 0), CurvePoint(-1, 0.5), CurvePoint(0.9, 0.8)]).clamped()
        XCTAssertEqual(curve.points, [CurvePoint(0, 0.5), CurvePoint(0.9, 0.8)])
    }

    func testHueCurveWraps() {
        // Reds (hue 0) desaturated, greens untouched.
        let curve = HueCurve(points: [CurvePoint(0, 0), CurvePoint(1 / 3.0, 1), CurvePoint(2 / 3.0, 1)])
        XCTAssertEqual(curve.value(atHue: 0), 0, accuracy: 1e-12)
        XCTAssertEqual(curve.value(atHue: 1), 0, accuracy: 1e-12)
        XCTAssertEqual(curve.value(atHue: 1 / 3.0), 1, accuracy: 1e-12)
        // Smooth across red from both sides.
        XCTAssertEqual(curve.value(atHue: 0.02), curve.value(atHue: 0.98), accuracy: 1e-9)
        XCTAssertEqual(curve.baked(count: 6).count, 6)
        XCTAssertTrue(HueCurve().isIdentity)
        XCTAssertEqual(HueCurve(points: [CurvePoint(0.5, 0.3)]).value(atHue: 0.1), 0.3)

        let curves = ColorCurves(hueVsSaturation: curve)
        let red = curves.apply(SIMD3(1, 0, 0))
        close(red, SIMD3(repeating: 0.2126))
    }

    func testLumaCurveKeepsColourDifferences() {
        let curves = ColorCurves(luma: ToneCurve(points: [CurvePoint(0, 0.1), CurvePoint(1, 1)]))
        let c = SIMD3(0.5, 0.2, 0.1)
        let out = curves.apply(c)
        XCTAssertEqual(out.x - out.y, c.x - c.y, accuracy: 1e-12)
        XCTAssertGreaterThan(out.x, c.x)
    }

    func testChannelCurves() {
        let curves = ColorCurves(red: ToneCurve(points: [CurvePoint(0, 0), CurvePoint(1, 0.5)]))
        close(curves.apply(SIMD3(1, 1, 1)), SIMD3(0.5, 1, 1))
    }
}

final class GradeTests: XCTestCase {
    func testNeutralGradeChangesNothing() {
        let c = SIMD3(0.3, 0.6, 0.9)
        close(ColorAdjustment().applyGrade(c), c)
        close(ColorGrade.applyWheels(c, lift: .neutral, gamma: .neutral, gain: .neutral), c)
    }

    func testWheels() {
        // Lift moves black, not white.
        close(ColorGrade.applyWheels(SIMD3(0, 0, 0), lift: ColorWheel(luma: 0.1), gamma: .neutral, gain: .neutral), SIMD3(repeating: 0.1))
        close(ColorGrade.applyWheels(SIMD3(1, 1, 1), lift: ColorWheel(luma: 0.1), gamma: .neutral, gain: .neutral), SIMD3(repeating: 1))
        // Gain scales; black stays.
        close(ColorGrade.applyWheels(SIMD3(0.5, 0.5, 0.5), lift: .neutral, gamma: .neutral, gain: ColorWheel(red: 0.2)), SIMD3(0.6, 0.5, 0.5))
        close(ColorGrade.applyWheels(SIMD3(0, 0, 0), lift: .neutral, gamma: .neutral, gain: ColorWheel(luma: 1)), SIMD3(0, 0, 0))
        // Gamma bends the middle and keeps both ends.
        let up = ColorGrade.applyWheels(SIMD3(0.25, 0, 1), lift: .neutral, gamma: ColorWheel(luma: 1), gain: .neutral)
        close(up, SIMD3(0.5, 0, 1))
    }

    func testPuckKeepsLumaAndReadsBack() {
        for hue in stride(from: 0.0, to: 360, by: 37) {
            let wheel = ColorWheel(hue: hue, strength: 0.6)
            XCTAssertEqual(luma(SIMD3(wheel.red, wheel.green, wheel.blue)), 0, accuracy: 1e-12)
            let puck = wheel.puck
            XCTAssertEqual(puck.strength, 0.6, accuracy: 1e-9)
            let d = abs(puck.hue - hue)
            XCTAssertLessThan(min(d, 360 - d), 1e-6, "hue \(hue)")
        }
        XCTAssertEqual(ColorWheel.neutral.puck.strength, 0)
    }

    func testSecondaryPicksItsRangeOnly() {
        var s = HSLSecondary(hue: 0, hueRange: 20, hueSoftness: 10)
        s.saturationLow = 0.2
        s.saturation = 0
        let red = SIMD3(0.8, 0.1, 0.1), green = SIMD3(0.1, 0.8, 0.1)
        XCTAssertEqual(s.mask(red), 1, accuracy: 1e-12)
        XCTAssertEqual(s.mask(green), 0, accuracy: 1e-12)
        XCTAssertEqual(s.mask(SIMD3(0.5, 0.5, 0.5)), 0, accuracy: 1e-12)   // grey: too little saturation
        close(s.apply(green), green)
        let out = s.apply(red)
        XCTAssertEqual(out.x, out.y, accuracy: 1e-9)   // made grey
        // Soft edge: half-way through the softness, partly picked.
        let edge = hueColor(25) * 0.8
        XCTAssertEqual(s.mask(edge), 0.5, accuracy: 0.02)
        s.invert = true
        XCTAssertEqual(s.mask(red), 0, accuracy: 1e-12)
        s.invert = false
        s.showMask = true
        close(s.apply(green), SIMD3(repeating: luma(green)))
        close(s.apply(red), red)
    }

    func testRotateHue() {
        let c = SIMD3(0.9, 0.2, 0.1)
        close(rotateHue(c, degrees: 360), c, 1e-9)
        let turned = rotateHue(c, degrees: 120)
        XCTAssertEqual(turned.sum(), c.sum(), accuracy: 1e-9)
        XCTAssertEqual(hsvOf(turned).h, 120 + hsvOf(c).h, accuracy: 3)
    }

    func testLookMixedByIntensity() {
        var color = ColorAdjustment()
        color.lut = .builtIn(.blackAndWhite, intensity: 0.5)
        let table = BuiltInLook.blackAndWhite.cube()
        let c = SIMD3(1.0, 0, 0)
        let full = table.apply(c)
        close(color.applyGrade(c, lut: table), (c + full) / 2)
        close(color.applyGrade(c, lut: table, intensity: 0), c)
    }

    func testBuiltInLooks() {
        for look in BuiltInLook.allCases {
            let cube = look.cube(size: 9)
            XCTAssertEqual(cube.values.count, 9 * 9 * 9 * 3, look.title)
            XCTAssertTrue(cube.values.allSatisfy(\.isFinite), look.title)
            XCTAssertEqual(LUTReference.builtIn(look).builtInLook, look)
        }
        let bw = BuiltInLook.blackAndWhite.transform(SIMD3(0.2, 0.7, 0.4))
        XCTAssertEqual(bw.x, bw.y); XCTAssertEqual(bw.y, bw.z)
        // Vivid gaming adds saturation.
        let c = SIMD3(0.6, 0.4, 0.3)
        XCTAssertGreaterThan(hsvOf(BuiltInLook.vividGaming.transform(c)).s, hsvOf(c).s)
        XCTAssertLessThan(hsvOf(BuiltInLook.bleachBypass.transform(c)).s, hsvOf(c).s)
    }

    func testMatchMovesStatsAcross() {
        let source = LabStats(mean: SIMD3(40, 5, 5), deviation: SIMD3(10, 4, 4))
        let target = LabStats(mean: SIMD3(60, -5, 10), deviation: SIMD3(20, 8, 2))
        let match = ColorMatch(source: source, target: target)
        // A colour at the source's mean lands on the target's mean.
        let c = Lab.toRGB(source.mean)
        let out = Lab.from(match.apply(c))
        XCTAssertEqual(out.x, 60, accuracy: 0.5); XCTAssertEqual(out.y, -5, accuracy: 0.5); XCTAssertEqual(out.z, 10, accuracy: 0.5)
        var none = match; none.strength = 0
        close(none.apply(c), c)
        // Lab round trip.
        close(Lab.toRGB(Lab.from(SIMD3(0.2, 0.5, 0.8))), SIMD3(0.2, 0.5, 0.8), 1e-6)
    }
}

final class ColorModelTests: XCTestCase {
    func testOldColourStillOpens() throws {
        let old = #"{"exposure":1,"contrast":1.2,"saturation":0.5,"temperature":0,"tint":0}"#
        let color = try JSONDecoder().decode(ColorAdjustment.self, from: Data(old.utf8))
        XCTAssertEqual(color.exposure, 1)
        XCTAssertNil(color.lut)
        XCTAssertEqual(color.grade, .identity)
        XCTAssertTrue(color.isBasicOnly)
        // Written back the same way: no grade or look when there is none.
        let written = String(decoding: try JSONEncoder().encode(color), as: UTF8.self)
        XCTAssertFalse(written.contains("grade")); XCTAssertFalse(written.contains("lut"))
        // Partial grades open too.
        let partial = #"{"exposure":0,"contrast":1,"saturation":1,"temperature":0,"tint":0,"grade":{"lift":{"red":0.1,"green":0,"blue":0,"luma":0},"secondary":{"hue":200}},"lut":{"id":"builtin.warmFilm"}}"#
        let p = try JSONDecoder().decode(ColorAdjustment.self, from: Data(partial.utf8))
        XCTAssertEqual(p.grade.lift.red, 0.1)
        XCTAssertEqual(p.grade.secondary?.hue, 200)
        XCTAssertEqual(p.grade.secondary?.hueRange, 25)
        XCTAssertEqual(p.lut?.builtInLook, .warmFilm)
        XCTAssertEqual(p.lut?.intensity, 1)
    }

    func testOldProjectClipsOpen() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.adjust(clip.id) { $0.color.exposure = 0.5 }
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        var tracks = json["tracks"] as! [[String: Any]]
        var clips = tracks[0]["clips"] as! [[String: Any]]
        var color = clips[0]["color"] as! [String: Any]
        XCTAssertNil(color["grade"]); XCTAssertNil(color["lut"])
        color["tint"] = nil   // even a missing basic value opens with its default
        clips[0]["color"] = color
        tracks[0]["clips"] = clips
        json["tracks"] = tracks
        let read = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(read, p)
    }

    func testGradeSurvivesSaving() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        var grade = ColorGrade()
        grade.curves.luma = ToneCurve(points: [CurvePoint(0, 0.05), CurvePoint(0.5, 0.55), CurvePoint(1, 1)])
        grade.curves.hueVsSaturation = HueCurve(points: [CurvePoint(0.1, 1.5)])
        grade.lift = ColorWheel(hue: 200, strength: 0.3)
        grade.secondary = HSLSecondary(hue: 25)
        grade.match = ColorMatch(source: LabStats(mean: SIMD3(50, 0, 0), deviation: SIMD3(1, 1, 1)),
                                 target: LabStats(mean: SIMD3(55, 2, 2), deviation: SIMD3(1, 1, 1)))
        try p.setGrade(grade, of: clip.id)
        try p.setLUT(.imported(UUID(), name: "Film", intensity: 0.7), of: clip.id)
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertFalse(p.clip(clip.id)!.color.isIdentity)
    }

    func testLUTEditsAndKeyframes() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        XCTAssertThrowsError(try p.setLUTIntensity(0.5, of: clip.id, at: nil))   // no look yet
        try p.setLUT(.builtIn(.tealOrange, intensity: 3), of: clip.id)
        XCTAssertEqual(p.clip(clip.id)!.color.lut?.intensity, 1)
        try p.setLUTIntensity(0.4, of: clip.id, at: nil)
        XCTAssertEqual(p.clip(clip.id)!.color.lut?.intensity, 0.4)

        try p.setLUTIntensityKeyframing(true, of: clip.id, at: s(1))
        try p.setLUTIntensity(1, of: clip.id, at: s(3))
        let lut = p.clip(clip.id)!.color.lut!
        XCTAssertEqual(lut.intensityKeyframes.count, 2)
        XCTAssertEqual(lut.intensity(at: s(2)), 0.7, accuracy: 1e-9)
        XCTAssertThrowsError(try p.setLUTIntensity(1, of: clip.id, at: s(30)))   // outside the clip
        try p.removeLUTIntensityKeyframe(of: clip.id, at: s(3))
        XCTAssertEqual(p.clip(clip.id)!.color.lut!.intensityKeyframes.count, 1)
        try p.setLUTIntensityKeyframing(false, of: clip.id, at: s(2))
        XCTAssertEqual(p.clip(clip.id)!.color.lut!.intensity, 0.4, accuracy: 1e-9)
        XCTAssertEqual(p.clipsUsingLUT("builtin.tealOrange"), [clip.id])

        try p.setLUT(nil, of: clip.id)
        XCTAssertNil(p.clip(clip.id)!.color.lut)
        XCTAssertEqual(p.problems(), [])

        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.setLUT(.builtIn(.warmFilm), of: clip.id))
    }

    func testAdjustKeepsGradeInRange() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.adjust(clip.id) {
            $0.color.grade.gain = ColorWheel(red: 5, luma: .nan)
            $0.color.grade.secondary = HSLSecondary(hue: 400)
            $0.color.lut = .builtIn(.coolNight, intensity: -1)
        }
        let color = p.clip(clip.id)!.color
        XCTAssertEqual(color.grade.gain, ColorWheel(red: 1))
        XCTAssertEqual(color.grade.secondary!.hue, 40, accuracy: 1e-9)
        XCTAssertEqual(color.lut?.intensity, 0)
    }
}

final class ScopeTests: XCTestCase {
    private func frame(_ colors: [(UInt8, UInt8, UInt8)], width: Int, layout: FramePixels.Layout = .rgba) -> FramePixels {
        var bytes: [UInt8] = []
        for c in colors {
            bytes += layout == .rgba ? [c.0, c.1, c.2, 255] : [c.2, c.1, c.0, 255]
        }
        return FramePixels(width: width, height: colors.count / width, layout: layout, bytes: bytes)
    }

    func testWaveformAndParade() {
        // Left column black, right column white, two rows.
        let pixels = frame([(0, 0, 0), (255, 255, 255), (0, 0, 0), (255, 0, 0)], width: 2)
        let a = ScopeAnalysis.analyse(pixels, kinds: [.waveform, .parade], levels: 11)
        let wave = a.waveform!
        XCTAssertEqual(wave.width, 2); XCTAssertEqual(wave.height, 11)
        XCTAssertEqual(wave.counts[10 * 2 + 0], 2)    // bottom row, left column: both black pixels
        XCTAssertEqual(wave.counts[0 * 2 + 1], 1)     // top row, right column: white
        let red = a.parade![0]
        XCTAssertEqual(red.counts[0 * 2 + 1], 2)      // both right pixels have full red
        XCTAssertEqual(a.parade![1].counts[10 * 2 + 1], 1)
        XCTAssertNil(a.vectorscope); XCTAssertNil(a.histogram)
    }

    func testVectorscopeAndHistogram() {
        let pixels = frame([(128, 128, 128), (255, 0, 0), (0, 0, 255), (128, 128, 128)], width: 2, layout: .bgra)
        let a = ScopeAnalysis.analyse(pixels, kinds: [.vectorscope, .histogram], vectorSize: 65)
        let v = a.vectorscope!
        XCTAssertEqual(v.counts[32 * 65 + 32], 2)   // greys in the centre
        let red = ScopeAnalysis.vectorTarget(SIMD3(1, 0, 0), side: 65)
        XCTAssertEqual(v.counts[Int(red.y.rounded()) * 65 + Int(red.x.rounded())], 1)
        XCTAssertLessThan(red.y, 32)                 // red is up
        let blue = ScopeAnalysis.vectorTarget(SIMD3(0, 0, 1), side: 65)
        XCTAssertGreaterThan(blue.x, 32)             // blue is right
        let h = a.histogram!
        XCTAssertEqual(h.red[255], 1); XCTAssertEqual(h.blue[255], 1); XCTAssertEqual(h.red[128], 2)
        XCTAssertEqual(h.luma.reduce(0, +), 4)
        XCTAssertEqual(v.intensities().max(), 1)
    }

    func testAutoBalancesAWarmCast() {
        // A warm-cast frame: warm highlights, shadows and midtones.
        var colors: [(UInt8, UInt8, UInt8)] = []
        for i in 0..<400 {
            switch i % 4 {
            case 0: colors.append((230, 214, 190))
            case 1: colors.append((31, 26, 20))
            default: colors.append((120, 105, 80))
            }
        }
        let result = ColorAnalysis.auto(frame(colors, width: 20), share: 0.25)
        let h = result.highlights * pow(2, result.exposure / 2.2)
        let balanced = h * (SIMD3(repeating: 1) + result.gain.offsets)
        XCTAssertEqual(balanced.x, balanced.z, accuracy: 0.01)
        XCTAssertEqual(balanced.x, balanced.y, accuracy: 0.01)
        XCTAssertLessThan(result.gain.blue, 0.3 + 1e-9)
        XCTAssertGreaterThan(result.gain.blue, 0)
        XCTAssertLessThan(result.gain.red, 0)
        // Highlights never pushed past white.
        XCTAssertLessThanOrEqual(luma(h), 0.98)

        var (p, video, _, _, v1, _) = makeProject()
        let clip = try! p.append(media: video, toTrack: v1)
        try! p.applyAutoColor(result, to: clip.id)
        XCTAssertEqual(p.clip(clip.id)!.color.exposure, result.exposure, accuracy: 1e-12)
    }

    func testLabStatsAndMatch() {
        let grey = frame(Array(repeating: (128, 128, 128), count: 16), width: 4)
        let stats = ColorAnalysis.labStats(grey)
        XCTAssertEqual(stats.mean.y, 0, accuracy: 0.01)
        XCTAssertEqual(stats.deviation.x, 0, accuracy: 1e-6)
        let blueish = frame(Array(repeating: (90, 110, 160), count: 16), width: 4)
        let match = ColorAnalysis.match(source: grey, reference: blueish)
        let out = match.apply(SIMD3(repeating: 128 / 255.0))
        close(out, SIMD3(90, 110, 160) / 255, 0.01)
    }
}

final class ColorKeyframeTests: XCTestCase {
    func testAnimatedColourAndItsValueAtAFrame() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        // Old files have none and keep writing none.
        let plain = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(p.clip(clip.id)!.color)) as! [String: Any]
        XCTAssertNil(plain["keyframes"])
        try p.setColorValue(.exposure, 1, of: clip.id, at: nil)
        XCTAssertEqual(p.clip(clip.id)!.color.exposure, 1)
        try p.setColorKeyframing(.exposure, true, of: clip.id, at: s(1))
        try p.setColorValue(.exposure, 9, of: clip.id, at: s(3))   // kept in range
        try p.setColorKeyframing(.vignetteAmount, true, of: clip.id, at: s(0))
        try p.setColorValue(.vignetteAmount, -1, of: clip.id, at: s(2))
        var color = p.clip(clip.id)!.color
        XCTAssertEqual(color.keyframes[.exposure]?.map(\.value), [1, 3])
        XCTAssertEqual(color.value(of: .exposure, at: s(2)), 2, accuracy: 1e-9)
        let frame = color.at(s(1))
        XCTAssertEqual(frame.keyframes, [:])
        XCTAssertEqual(frame.exposure, 1, accuracy: 1e-9)
        XCTAssertEqual(frame.grade.vignette.amount, -0.5, accuracy: 1e-9)
        XCTAssertThrowsError(try p.setColorValue(.exposure, 1, of: clip.id, at: nil))   // which keyframe?
        XCTAssertThrowsError(try p.setColorValue(.exposure, 1, of: clip.id, at: s(30)))   // outside the clip
        // Written by name, read back the same.
        let back = try JSONDecoder().decode(ColorAdjustment.self, from: try JSONEncoder().encode(color))
        XCTAssertEqual(back, color)
        // Through the keyframe graph like any other number.
        XCTAssertEqual(try p.keyframeTimes(.color(.exposure), of: clip.id), [s(1), s(3)])
        _ = try p.moveKeyframes(.color(.exposure), of: clip.id, at: [s(3)], by: s(1))
        XCTAssertEqual(try p.keyframeTimes(.color(.exposure), of: clip.id), [s(1), s(4)])
        // Off keeps the value it has there; removing the last keyframe keeps its value.
        try p.setColorKeyframing(.exposure, false, of: clip.id, at: s(4))
        color = p.clip(clip.id)!.color
        XCTAssertNil(color.keyframes[.exposure])
        XCTAssertEqual(color.exposure, 3, accuracy: 1e-9)
        try p.removeColorKeyframe(.vignetteAmount, of: clip.id, at: s(0))
        try p.removeColorKeyframe(.vignetteAmount, of: clip.id, at: s(2))
        color = p.clip(clip.id)!.color
        XCTAssertEqual(color.keyframes, [:])
        XCTAssertEqual(color.grade.vignette.amount, -1)
        XCTAssertEqual(p.problems(), [])
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.setColorKeyframing(.tint, true, of: clip.id, at: s(1)))
    }

    func testKeyframesAreTidiedAndUnknownNumbersDropped() throws {
        let json = #"{"exposure":0,"keyframes":{"contrast":[{"time":705600000,"value":5,"easing":"linear"},{"time":0,"value":-1,"easing":"linear"},{"time":705600000,"value":1.5,"easing":"hold"}],"future":[],"tint":[]}}"#
        let color = try JSONDecoder().decode(ColorAdjustment.self, from: Data(json.utf8))
        XCTAssertEqual(color.keyframes.count, 2)   // contrast and tint; the unknown one is dropped
        let tidy = color.clamped()
        XCTAssertEqual(tidy.keyframes[.contrast]?.map(\.value), [0, 1.5])
        XCTAssertNil(tidy.keyframes[.tint])
        XCTAssertEqual(ColorParameter.allCases.count, 16)
    }
}

final class SecondaryColorTests: XCTestCase {
    func testHueAndSaturationCurves() throws {
        let red = SIMD3<Double>(0.8, 0.2, 0.2), grey = SIMD3<Double>(repeating: 0.4)
        // Old curves are written as before.
        let plain = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(ColorCurves())) as! [String: Any]
        XCTAssertEqual(Set(plain.keys), ["luma", "red", "green", "blue", "hueVsSaturation"])
        // Hue vs hue at 2 everywhere turns every hue half way round; grey stays grey.
        let turn = ColorCurves(hueVsHue: HueCurve(points: [CurvePoint(0, 2)]))
        XCTAssertEqual(hsvOf(turn.apply(red)).h, 180, accuracy: 1)
        for i in 0..<3 { XCTAssertEqual(turn.apply(grey)[i], 0.4, accuracy: 1e-12) }
        // Hue vs luma darkens red, leaves grey.
        let darker = ColorCurves(hueVsLuma: HueCurve(points: [CurvePoint(0, 0.5), CurvePoint(0.5, 1)]))
        XCTAssertLessThan(luma(darker.apply(red)), luma(red))
        XCTAssertEqual(darker.apply(grey), grey)
        // Luma vs saturation at 0 for dark colours takes their colour away, not a bright one's.
        let lumaSat = ColorCurves(lumaVsSaturation: LevelCurve(points: [CurvePoint(0, 0), CurvePoint(0.2, 0), CurvePoint(0.6, 1)]))
        let dark = lumaSat.apply(SIMD3(0.3, 0.05, 0.05))
        XCTAssertEqual(dark.x, dark.y, accuracy: 1e-9)
        XCTAssertEqual(lumaSat.apply(SIMD3(1, 0.8, 0.8)), SIMD3(1, 0.8, 0.8))
        // Saturation vs saturation: only the vivid colour is tamed.
        let tame = ColorCurves(saturationVsSaturation: LevelCurve(points: [CurvePoint(0.5, 1), CurvePoint(1, 0.5)]))
        XCTAssertLessThan(hsvOf(tame.apply(SIMD3(1, 0, 0))).s, 1)
        XCTAssertEqual(tame.apply(SIMD3(0.5, 0.45, 0.4)), SIMD3(0.5, 0.45, 0.4))
        XCTAssertFalse(turn.isIdentity)
        let back = try JSONDecoder().decode(ColorCurves.self, from: JSONEncoder().encode(turn.clamped()))
        XCTAssertEqual(back, turn.clamped())
    }

    func testSecondaryPreviewAndCorrection() throws {
        var s = HSLSecondary(hue: 0, hueRange: 20, hueSoftness: 10)
        let plain = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(s)) as! [String: Any]
        XCTAssertNil(plain["maskPreview"]); XCTAssertNil(plain["temperature"])
        let red = SIMD3<Double>(0.8, 0.2, 0.2), blue = SIMD3<Double>(0.2, 0.2, 0.8)
        s.temperature = 1
        XCTAssertFalse(s.isIdentity)
        XCTAssertGreaterThan(s.apply(red).x, red.x)
        XCTAssertEqual(s.apply(blue), blue)   // outside the range
        s.contrast = 1
        XCTAssertGreaterThan(s.apply(red).x - s.apply(red).z, red.x - red.z)
        s.showMask = true
        s.maskPreview = .whiteOnBlack
        XCTAssertEqual(s.apply(red), SIMD3(repeating: 1))
        XCTAssertEqual(s.apply(blue), SIMD3(repeating: 0))
        s.maskPreview = .colorOnBlack
        XCTAssertEqual(s.apply(blue), SIMD3(repeating: 0))
        XCTAssertEqual(s.apply(red), red)
        // A preview style from a newer version shows as the plain one; out of range is kept in range.
        let json = #"{"maskPreview":"future","temperature":4,"blur":-1}"#
        let read = try JSONDecoder().decode(HSLSecondary.self, from: Data(json.utf8)).clamped()
        XCTAssertEqual(read.maskPreview, .colorOnGray)
        XCTAssertEqual(read.temperature, 1); XCTAssertEqual(read.blur, 0)
    }

    func testTheEyedropperPicksAroundTheSamples() throws {
        let skin = [SIMD3<Double>(0.9, 0.6, 0.45), SIMD3(0.8, 0.5, 0.35), SIMD3(0.95, 0.7, 0.55)]
        let base = HSLSecondary(hue: 200)
        let s = try XCTUnwrap(base.picked(from: skin))
        XCTAssertEqual(s.hue, 25, accuracy: 5)
        for c in skin { XCTAssertGreaterThan(s.mask(c), 0.99) }
        XCTAssertLessThan(s.mask(SIMD3(0.2, 0.4, 0.9)), 0.01)
        // Across red: the centre is red, not cyan.
        let reds = [SIMD3<Double>(0.9, 0.1, 0.2), SIMD3(0.9, 0.2, 0.1)]
        let r = try XCTUnwrap(base.picked(from: reds))
        XCTAssertLessThan(Swift.min(r.hue, 360 - r.hue), 2)
        // Only greys: every hue; nothing: nothing.
        XCTAssertEqual(base.picked(from: [SIMD3(repeating: 0.5)])?.hueRange, 180)
        XCTAssertNil(base.picked(from: []))
    }
}

final class AutoToneTests: XCTestCase {
    /// A frame of tones from `low` to `high` (luma-ish), in a colour cast.
    private func frame(_ low: Double, _ high: Double, cast: SIMD3<Double> = SIMD3(1, 1, 1), count: Int = 400) -> [SIMD3<Double>] {
        (0..<count).map { i in cast * (low + (high - low) * Double(i) / Double(count - 1)) }
    }

    func testDarkFlatBlueFramesAreLiftedOpenedAndWarmed() {
        let dark = AutoTone.suggest(FrameColorStats.measure(frame(0.02, 0.35)))
        XCTAssertGreaterThan(dark.exposure, 0.5)
        let flat = AutoTone.suggest(FrameColorStats.measure(frame(0.35, 0.6)))
        XCTAssertGreaterThan(flat.contrast, 1)
        XCTAssertGreaterThan(flat.whites, 0)        // nothing near white: the brightest are brought up
        XCTAssertLessThan(flat.blacks, 0)           // nothing near black: the darkest are brought down
        let blue = AutoTone.suggest(FrameColorStats.measure(frame(0.1, 0.9, cast: SIMD3(0.85, 0.95, 1.1))))
        XCTAssertGreaterThan(blue.temperature, 0)
        let green = AutoTone.suggest(FrameColorStats.measure(frame(0.1, 0.9, cast: SIMD3(0.9, 1.1, 0.9))))
        XCTAssertGreaterThan(green.tint, 0)   // a green cast is answered with magenta
    }

    func testAWellExposedNeutralFrameIsLeftAndAStrongColourIsKept() {
        let good = AutoTone.suggest(FrameColorStats.measure(frame(0.0, 0.95)))
        XCTAssertEqual(good.temperature, 0); XCTAssertEqual(good.tint, 0)
        XCTAssertLessThan(abs(good.exposure), 0.5)   // its median is 0.475: a touch darker towards 0.42
        // A sunset is orange on purpose: no white balance.
        let sunset = AutoTone.suggest(FrameColorStats.measure(frame(0.1, 0.9, cast: SIMD3(1.1, 0.55, 0.2))))
        XCTAssertEqual(sunset.temperature, 0); XCTAssertEqual(sunset.tint, 0)
        XCTAssertEqual(AutoTone.suggest(FrameColorStats.measure([])), .none)
        let stats = FrameColorStats.measure([SIMD3(.nan, 0, 0), SIMD3(2, 2, 2)])
        XCTAssertEqual(stats.lumaHistogram.reduce(0, +), 1)
        XCTAssertEqual(stats.highlights, SIMD3(1, 1, 1))
    }

    func testApplyingIsOneEditKeptInRangeAndKeyframeAware() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        let tone = AutoTone(exposure: 1.5, contrast: 1.2, whites: 3, blacks: -0.4, temperature: 0.3, tint: -0.1)
        try p.setColorKeyframing(.exposure, true, of: clip.id, at: s(1))
        try p.applyAutoTone(tone, to: clip.id, at: s(2))
        let color = p.clip(clip.id)!.color
        XCTAssertEqual(color.keyframes[.exposure]?.map(\.value), [0, 1.5])
        XCTAssertEqual(color.contrast, 1.2); XCTAssertEqual(color.grade.tone.whites, 1); XCTAssertEqual(color.grade.tone.blacks, -0.4)
        XCTAssertEqual(color.temperature, 0.3); XCTAssertEqual(color.tint, -0.1)
        XCTAssertEqual(p.problems(), [])
    }
}

final class ColorExportAndSecondariesTests: XCTestCase {
    /// The same text the Rust core's test expects, so the two write the same file.
    static let identityCube = """
    TITLE "Plain"
    LUT_3D_SIZE 2
    0.000000 0.000000 0.000000
    1.000000 0.000000 0.000000
    0.000000 1.000000 0.000000
    1.000000 1.000000 0.000000
    0.000000 0.000000 1.000000
    1.000000 0.000000 1.000000
    0.000000 1.000000 1.000000
    1.000000 1.000000 1.000000

    """

    func testTheExportedTableIsTheColourFunction() {
        XCTAssertEqual(ColorAdjustment().exportedLUT(size: 2, title: "Plain").cubeText(), Self.identityCube)
        let grey = SIMD3<Double>(repeating: 0.5)
        XCTAssertGreaterThan(ColorAdjustment(exposure: 1).colorFunction(grey).x, 0.6)
        let warm = ColorAdjustment(temperature: 0.5).colorFunction(grey)
        XCTAssertGreaterThan(warm.x, warm.z)
        // A look's table is mixed in by its intensity; at 1 black & white makes every colour grey.
        let bw = ColorAdjustment(lut: .builtIn(.blackAndWhite))
        let table = bw.exportedLUT(size: 9, lut: BuiltInLook.blackAndWhite.cube())
        let red = table.apply(SIMD3(0.9, 0.1, 0.1))
        XCTAssertEqual(red.x, red.y, accuracy: 0.02); XCTAssertEqual(red.y, red.z, accuracy: 0.02)
        // Everything is kept in 0…1; the size is kept in range.
        let hot = ColorAdjustment(exposure: 3).exportedLUT(size: 1)
        XCTAssertEqual(hot.size, 2)
        XCTAssertTrue(hot.values.allSatisfy { $0 >= 0 && $0 <= 1 })
        // The white balance at no change is no change.
        let m = ColorAdjustment.whiteBalance(temperature: 0, tint: 0)
        for i in 0..<3 { for j in 0..<3 { XCTAssertEqual(m[i][j], i == j ? 1 : 0, accuracy: 1e-6) } }
    }

    func testSecondariesAreAListThatOlderFilesAndAppsStillRead() throws {
        // A file with one secondary reads as a list of one, and is written back the old way.
        let old = #"{"curves":{},"lift":{"red":0,"green":0,"blue":0,"luma":0},"gamma":{"red":0,"green":0,"blue":0,"luma":0},"gain":{"red":0,"green":0,"blue":0,"luma":0},"secondary":{"hue":120,"hueShift":30}}"#
        let one = try JSONDecoder().decode(ColorGrade.self, from: Data(old.utf8))
        XCTAssertEqual(one.secondaries.count, 1); XCTAssertEqual(one.secondary?.hue, 120)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(one)) as! [String: Any]
        XCTAssertNotNil(written["secondary"]); XCTAssertNil(written["secondaries"])
        // Two: the list, and its first as `secondary` for older apps; the list wins when read.
        var two = one
        two.secondaries.append(HSLSecondary(hue: 0))
        let both = try JSONSerialization.jsonObject(with: JSONEncoder().encode(two)) as! [String: Any]
        XCTAssertEqual((both["secondaries"] as? [Any])?.count, 2)
        XCTAssertEqual(try JSONDecoder().decode(ColorGrade.self, from: JSONEncoder().encode(two)), two)
        // Applied in order: the second is keyed on what the first gave.
        var first = HSLSecondary(hue: 0, hueRange: 20, hueSoftness: 5); first.hueShift = 120   // red to green
        var second = HSLSecondary(hue: 120, hueRange: 20, hueSoftness: 5); second.brightness = -0.3
        let grade = ColorGrade(secondaries: [first, second])
        let red = SIMD3<Double>(0.8, 0.1, 0.1)
        XCTAssertLessThan(luma(grade.applyAfterLook(red)), luma(first.apply(red)))
        // Switched off, all of them; the first stays reachable as `secondary`, and nil clears.
        XCTAssertEqual(ColorGrade(secondaries: [first, second], off: [.secondary]).active.secondaries, [])
        var g = grade
        g.secondary = nil
        XCTAssertEqual(g.secondaries, [])
        XCTAssertEqual(ColorGrade(secondaries: Array(repeating: first, count: 12)).clamped().secondaries.count, ColorGrade.maxSecondaries)
    }
}
