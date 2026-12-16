import EditorCore
import XCTest
@testable import Editor

final class VoiceRepairTests: XCTestCase {
    @MainActor
    func testMeasureLearnAndUndoWithoutDuplicatingEnhancement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = EditorModel(project: project, store: store)
        await model.open()
        defer { model.close() }
        let clip = try XCTUnwrap(model.project.audioTracks.first?.clips.first)
        let report = await model.measureLoudness(scope: .clip(clip.id))
        XCTAssertNotNil(report.integrated)
        XCTAssertNotNil(report.truePeak)
        XCTAssertFalse(model.loudnessProgress.isMeasuring)

        XCTAssertTrue(model.enhanceVoice(clipID: clip.id, strength: 0.4))
        let before = try XCTUnwrap(model.project.clip(clip.id)?.audioEffects.first)
        let learned = await model.learnNoiseProfile(clipID: clip.id,
                                                    range: TimeRange(start: clip.start, duration: Time(seconds: 1)))
        XCTAssertTrue(learned)
        let effects = try XCTUnwrap(model.project.clip(clip.id)?.audioEffects)
        XCTAssertEqual(effects.map(\.id), [before.id])
        XCTAssertNotNil(effects.first?.noiseProfile)
        XCTAssertEqual(effects.first?.parameters, before.parameters)
        model.undo()
        XCTAssertEqual(model.project.clip(clip.id)?.audioEffects, [before])
        XCTAssertTrue(model.project.problems().isEmpty)
    }

    @MainActor
    func testCancelledRepairDoesNotChangeClipOrMixer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = EditorModel(project: project, store: store)
        await model.open()
        defer { model.close() }
        let original = model.project
        let clip = try XCTUnwrap(original.audioTracks.first?.clips.first)
        let task = Task { @MainActor in
            let noise = await model.learnNoiseProfile(clipID: clip.id, range: nil)
            let level = await model.normalizeLoudness(target: .podcast, scope: .clip(clip.id))
            let mix = await model.normalizeLoudness(target: .podcast, scope: .mix)
            return noise || level || mix
        }
        task.cancel()
        let changed = await task.value
        XCTAssertFalse(changed)
        XCTAssertFalse(model.loudnessProgress.isMeasuring)
        XCTAssertEqual(model.project, original)
    }
}
