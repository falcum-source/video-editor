import EditorCore
import Foundation
import XCTest
@testable import Editor

final class ExportPictureTests: XCTestCase {
    func testQueuedAndSharedProjectsKeepTheirMasksButRenderCorrections() throws {
        for mode in SecondaryPreview.allCases {
            var key = HSLSecondary(hue: 145)
            key.showMask = true
            key.maskPreview = mode
            key.temperature = 0.3
            key.blur = 0.5
            var early = HSLSecondary(hue: 15)
            early.tint = -0.25
            var last = HSLSecondary(hue: 270)
            last.showMask = true
            last.contrast = 0.1
            let color = ColorAdjustment(grade: ColorGrade(secondaries: [early, key, last]))
            var project = Project(name: "Shared")
            project.tracks[0].clips = [Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 2), color: color)]
            let clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 2), color: color)
            project.nested = [NestedSequence(name: "Scene", tracks: [Track(kind: .video, name: "V1", clips: [clip])])]
            let item = try ExportQueueItem(project: project, settings: ExportSettings(codec: .h264), title: "Movie")
            let restored = try JSONDecoder().decode(ExportQueueItem.self, from: JSONEncoder().encode(item))
            let snapshot = try XCTUnwrap(restored.snapshot)
            let rendered = snapshot.withoutGradePreviews()
            XCTAssertEqual(snapshot, project)
            key.showMask = false
            last.showMask = false
            XCTAssertEqual(rendered.tracks[0].clips[0].color.grade.secondaries, [early, key, last])
            XCTAssertEqual(rendered.nested[0].tracks[0].clips[0].color.grade.secondaries, [early, key, last])
            XCTAssertEqual(rendered.withoutGradePreviews(), rendered)
        }
    }
}
