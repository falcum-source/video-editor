import EditorCore
import XCTest
@testable import Editor

final class EffectParameterDisplayTests: XCTestCase {
    func testEveryRadiantGlowParameterIsInExactlyOneGroup() {
        let groups = RadiantGlowSection.allCases
        let keys = groups.flatMap(\.parameters).map(\.key)
        XCTAssertEqual(keys.count, 13)
        XCTAssertEqual(Set(keys), Set(EffectKind.radiantGlow.parameters.map(\.key)))
        XCTAssertEqual(RadiantGlowSection.light.parameters.first?.key, "radius")
        XCTAssertEqual(RadiantGlowSection.colour.parameters.first?.key, "tintAmount")
        XCTAssertEqual(RadiantGlowSection.output.parameters.map(\.key), ["quality", "blend", "glowOnly"])
        XCTAssertTrue(groups.allSatisfy { $0.parameters.count <= 5 && !$0.hint.isEmpty })
    }

    func testChoicesAndQualityTrackTheRendererAcrossInterpolatedKeys() throws {
        for key in ["luminanceOnly", "glowOnly", "blend"] {
            let control = EffectParameterDisplay(.radiantGlow, key)
            let choices = try XCTUnwrap(control.choices)
            XCTAssertEqual(choices, key == "blend" ? ["Add", "Screen"] : ["Off", "On"])
            XCTAssertEqual(control.value(0.4999), 0)
            XCTAssertEqual(control.value(0.5), 1)
            XCTAssertEqual(control.value(0.8), 1)
        }
        let quality = EffectParameterDisplay(.radiantGlow, "quality")
        let parameter = try XCTUnwrap(EffectKind.radiantGlow.parameter("quality"))
        XCTAssertNil(quality.choices)
        XCTAssertEqual(quality.step, 1)
        XCTAssertEqual(parameter.range, 4...12)
        for level in 4...12 {
            let n = Double(level)
            XCTAssertEqual(quality.value(n), n)
            XCTAssertEqual(quality.value(n - 0.5), n)
            XCTAssertEqual(quality.detail(n), "Up to \(level) blur levels")
        }
        let exposure = EffectParameterDisplay(.radiantGlow, "exposure")
        XCTAssertNil(exposure.step)
        XCTAssertEqual(exposure.value(-1.25), -1.25)
        XCTAssertTrue(exposure.reading(-1, unit: "").hasSuffix(" stop"))
        XCTAssertTrue(exposure.reading(1.25, unit: "").hasSuffix(" stops"))
        let blur = EffectParameterDisplay(.motionBlur, "quality")
        XCTAssertEqual(blur.detail(2), "Optical flow at quarter resolution")
        XCTAssertNil(EffectParameterDisplay(.glow, "radius").step)
    }

    func testEveryGroupEditsAtSourceTimeIncludingOnAReversedSharedClip() throws {
        var p = Project(name: "Glow controls")
        let item = MediaItem(name: "Shot", kind: .video, fileName: "clip.mov", duration: Time(seconds: 5))
        p.media = [item]
        let first = try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: .zero).id
        let otherTrack = p.addTrack(.video)
        let second = try p.insert(media: item.id, inTrack: otherTrack, at: .zero).id
        try p.setReversed(second, true)
        let a = try p.addEffect(.radiantGlow, to: first)
        let b = try p.addEffect(.radiantGlow, to: second)
        let time = Time(seconds: 1)
        func shared(_ project: Project) throws -> SharedEffect {
            try XCTUnwrap(EffectSelection(project: project, path: [], primary: first,
                                          chosen: [first, second])?.shared.first)
        }
        for parameter in RadiantGlowSection.allCases.flatMap(\.parameters) {
            let key = parameter.key
            try p.setKeyframing(true, parameter: key, of: b.id, in: second, at: .zero)
            let row = try shared(p)
            var history = History(p)
            try history.perform("Adjust effects") {
                try row.apply(.value(key, parameter.range.upperBound, time), to: &$0)
            }
            let reopened = try ProjectFile.decode(ProjectFile.encode(history.project))
            let front = try XCTUnwrap(reopened.clip(first)?.effects.first)
            let back = try XCTUnwrap(reopened.clip(second)?.effects.first)
            XCTAssertEqual(front.id, a.id)
            XCTAssertEqual(front.value(key, at: time), parameter.range.upperBound)
            XCTAssertTrue(front.parameters[key]?.keyframes.isEmpty == true)
            let keys = try XCTUnwrap(back.parameters[key]?.keyframes)
            XCTAssertEqual(keys.count, 2)
            XCTAssertEqual(keys.first?.time, Time(seconds: 4))
            XCTAssertEqual(keys.first?.value, parameter.range.upperBound)
            XCTAssertFalse(try shared(reopened).mixed(key, at: time))
            XCTAssertTrue(history.undo())
            XCTAssertEqual(history.project, p)
        }

        for (key, values) in [("quality", [8.6, 9.2, 9.7]), ("blend", [0.2, 0.49, 0.5])] {
            try p.setEffectParameter(key, of: a.id, in: first, to: values[0], at: nil)
            try p.setEffectParameter(key, of: b.id, in: second, to: values[1], at: time)
            XCTAssertFalse(try shared(p).mixed(key, at: time))
            try p.setEffectParameter(key, of: b.id, in: second, to: values[2], at: time)
            XCTAssertTrue(try shared(p).mixed(key, at: time))
        }
    }
}
