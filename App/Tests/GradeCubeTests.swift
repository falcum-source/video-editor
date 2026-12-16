import EditorCore
import Foundation
import XCTest
@testable import Editor

final class GradeCubeTests: XCTestCase {
    func testSnapshotSamplesSourceTimeAndOmitsMaskPreviews() async throws {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 5), duration: Time(seconds: 3),
                        sourceStart: Time(seconds: 8), speed: 2)
        let ramp = [Keyframe(time: Time(seconds: 8), value: 0), Keyframe(time: Time(seconds: 12), value: 1)]
        clip.color.keyframes[.exposure] = ramp
        clip.color.lut = .builtIn(.blackAndWhite)
        clip.color.lut?.intensityKeyframes = ramp
        var key = HSLSecondary(hue: 0)
        key.showMask = true
        clip.color.grade.secondaries = [key, key]
        let snapshot = GradeCube(clip: clip, playhead: Time(seconds: 6), name: "Teal/\n\"Sky\"")
        XCTAssertTrue(clip.color.grade.secondaries.allSatisfy(\.showMask))
        clip.color = ColorAdjustment()

        let bytes = try await snapshot.data()
        let cube = try CubeLUT.parse(String(decoding: bytes, as: UTF8.self))
        XCTAssertEqual(cube.title, "Teal Sky Grade")
        XCTAssertEqual(cube.kind, .threeD)
        XCTAssertEqual(cube.size, 33)
        XCTAssertEqual(cube.entryCount, 35_937)
        // One second into the clip is source second ten, halfway through both ramps.
        let rgb = SIMD3(0.5, 0.25, 0.125)
        let expected = ColorAdjustment(exposure: 0.5, lut: .builtIn(.blackAndWhite, intensity: 0.5))
            .colorFunction(rgb, lut: BuiltInLook.blackAndWhite.cube())
        let actual = cube.apply(rgb)
        for i in 0..<3 { XCTAssertEqual(actual[i], expected[i], accuracy: 0.00001) }
    }

    func testImportedLookBakesIntoFileAndMissingLookFails() async throws {
        let library = LUTLibrary()
        library.projectsRoot = nil
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Invert.cube")
        let folder = LUTLibrary.folder(inProject: root)
        try Data("LUT_1D_SIZE 2\n1 1 1\n0 0 0\n".utf8).write(to: file)
        let look = try library.importFile(at: file, into: folder)
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 1))
        clip.color.lut = look.reference
        let snapshot = GradeCube(clip: clip, playhead: .zero, name: "Scene")
        let bytes = try await snapshot.data(library: library)
        let cube = try CubeLUT.parse(String(decoding: bytes, as: UTF8.self))
        XCTAssertEqual(cube.apply(SIMD3(0.25, 0.5, 0.75)).x, 0.75, accuracy: 0.00001)

        try library.remove(look.id, from: folder)
        do {
            _ = try await snapshot.data(library: library)
            XCTFail("A missing active look must not produce an incomplete file")
        } catch GradeCube.Failure.missingLook(let name) {
            XCTAssertEqual(name, "Invert")
        }
    }
}
