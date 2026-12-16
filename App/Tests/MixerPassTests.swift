import EditorCore
import XCTest
@testable import Editor

final class MixerPassTests: XCTestCase {
    func testFrameReplacementAndStationaryHold() throws {
        let rate = FrameRate.fps30
        var pass = MixerPass(rate: rate)
        pass.record(0.8, at: .zero)
        pass.record(0.5, at: Time(seconds: 0.001))
        pass.record(0.5, at: rate.frame)
        pass.record(0.2, at: Time(seconds: 1))
        pass.record(0.1, at: .zero)
        XCTAssertEqual(pass.points.map(\.time), [.zero, Time(seconds: 1) - rate.frame, Time(seconds: 1)])
        XCTAssertEqual(pass.points.map(\.value), [0.5, 0.5, 0.2])
    }

    @MainActor
    func testMixPassIsOneEditAndClearRestoresStaticLevel() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(name: "Mix")
        let bus = project.addSubmix()
        let track = try XCTUnwrap(project.audioTracks.first)
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer { model.release() }
        let end = Time(seconds: 1)
        let points: [(time: Time, value: Double)] = [(.zero, 0.25), (end, 0.75)]
        XCTAssertFalse(model.writeMixAutomation(points, parameter: .pan, strip: .master))
        for strip in [MixStrip.master, .track(track.id), .submix(bus.id)] {
            for parameter in MixAutomationParameter.allCases where strip != .master || parameter == .volume {
                XCTAssertTrue(model.writeMixAutomation(points, parameter: parameter, strip: strip))
                XCTAssertEqual(model.project.mixAutomation(parameter, of: strip).count, 2)
                model.undo()
                XCTAssertEqual(model.project, project)
                model.redo()
                XCTAssertTrue(model.removeMixAutomation(parameter, strip: strip, at: end))
                XCTAssertEqual(model.project.mixAutomation(parameter, of: strip).map(\.value), [0.25])
                XCTAssertTrue(model.removeMixAutomation(parameter, strip: strip))
                XCTAssertEqual(model.project, project)
            }
        }
    }
}
