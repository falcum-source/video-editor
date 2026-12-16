import EditorCore
import UIKit
import XCTest
@testable import Editor

/// The action registry on a real model: every catalogue entry runs, a few actions edit and undo, shortcuts.
final class EditorActionTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("actions-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func openDemo() async throws -> EditorModel {
        let store = ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        return model
    }

    func testEveryCatalogueEntryHasABehaviour() {
        XCTAssertEqual(EditorAction.all.map(\.id), ActionSpec.all.map(\.id))
        XCTAssertNotNil(EditorAction.named("effects.preset.hitShake"))
        XCTAssertEqual(EditorAction.catalog.actions.count, EditorAction.all.count)
    }

    func testPaletteCanReplaceTheFirstRecordingWithAnotherSource() async throws {
        let model = try await openDemo()
        try await MainActor.run {
            defer { model.close() }
            let first = try XCTUnwrap(model.project.media.first)
            let other = try XCTUnwrap(model.project.media.first { $0.id != first.id })
            let clip = try XCTUnwrap(model.project.tracks.flatMap(\.clips).first { $0.mediaID == first.id })
            let replace = try XCTUnwrap(model.action("media.replaceEverywhere"))
            model.selection = clip.id
            XCTAssertFalse(replace.isEnabled(model, argument: .id(first.id)))
            XCTAssertTrue(replace.isEnabled(model, argument: .id(other.id)))
            XCTAssertTrue(CommandPalette.available(replace, in: model))
            XCTAssertTrue(CommandPalette.available(try XCTUnwrap(model.action("clip.replaceWithMedia")), in: model))
            model.selection = nil
            XCTAssertFalse(CommandPalette.available(replace, in: model))
        }
    }

    @MainActor
    func testZoomWaitsForTheRevealedTimelineAndRunsOnce() {
        let zoom = TimelineZoom()
        XCTAssertNil(TimelineZoom.Step(actionID: "file.export"))
        XCTAssertEqual(TimelineZoom.Step(actionID: "view.zoomIn"), .wider)
        XCTAssertEqual(TimelineZoom.Step(actionID: "view.zoomOut"), .narrower)
        XCTAssertEqual(TimelineZoom.Step(actionID: "view.zoomToFit"), .fit)
        zoom.request(.narrower)
        zoom.request(.fit)
        zoom.request(.wider)
        let outgoing = TimelineSurface(frame: .zero)
        let current = TimelineSurface(frame: .zero)
        outgoing.attach(zoom)
        current.attach(zoom)
        XCTAssertTrue(zoom.takeRequests(for: outgoing).isEmpty)
        XCTAssertEqual(zoom.takeRequests(for: current), [.fit, .wider])
        XCTAssertTrue(zoom.takeRequests(for: current).isEmpty)
    }

    func testEditsPerformAndUndo() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            let track = model.project.videoTracks[0].id
            func clips() -> [Clip] { model.project.track(track)?.clips ?? [] }
            let before = clips().count
            XCTAssertEqual(before, 3)

            // Nothing selected: delete isn't possible and does nothing.
            model.selection = nil
            XCTAssertFalse(model.canPerform(actionID: "edit.delete"))
            XCTAssertFalse(model.perform(actionID: "edit.delete"))
            XCTAssertFalse(model.perform(actionID: "edit.nothing"))

            // Split at the playhead (⌘K), then undo (⌘Z).
            model.player.seek(to: Time(seconds: 1.5))
            XCTAssertTrue(model.canPerform(actionID: "edit.split"))
            XCTAssertTrue(model.perform(actionID: "edit.split"))
            XCTAssertEqual(clips().count, before + 1)
            XCTAssertEqual(model.undoName, "Split")
            XCTAssertTrue(model.perform(actionID: "edit.undo"))
            XCTAssertEqual(clips().count, before)
            XCTAssertTrue(model.perform(actionID: "edit.redo"))
            XCTAssertEqual(clips().count, before + 1)
            model.undo()

            // Select the clip under the playhead (D), then half speed and back.
            XCTAssertTrue(model.perform(actionID: "edit.selectClipAtPlayhead"))
            let first = try? XCTUnwrap(model.selectedClip)
            XCTAssertEqual(first?.id, clips().first?.id)
            XCTAssertTrue(model.perform(actionID: "speed.half"))
            XCTAssertEqual(model.selectedClip?.speed, 0.5)
            model.undo()
            XCTAssertEqual(model.selectedClip?.speed, 1)
            // A required argument: without it nothing happens; out of range is refused.
            XCTAssertFalse(model.perform(actionID: "speed.set"))
            XCTAssertFalse(model.perform(actionID: "speed.set", argument: .number(1000)))
            XCTAssertTrue(model.perform(actionID: "speed.set", argument: .number(2)))
            XCTAssertEqual(model.selectedClip?.speed, 2)
            model.undo()

            // Q: ripple trim the start to the playhead; what follows moves up.
            let second = clips()[1]
            XCTAssertTrue(model.perform(actionID: "trim.rippleStartToPlayhead"))
            XCTAssertEqual(clips()[0].duration, Time(seconds: 1.5))
            XCTAssertEqual(clips()[1].start, second.start - Time(seconds: 1.5))
            XCTAssertEqual(model.player.time, .zero)   // to where the trimmed clip starts
            model.undo()
            XCTAssertEqual(clips()[1].start, second.start)
            model.player.seek(to: Time(seconds: 1.5))

            // Marks and markers.
            XCTAssertTrue(model.perform(actionID: "marks.in"))
            XCTAssertEqual(model.inPoint, Time(seconds: 1.5))
            XCTAssertTrue(model.perform(actionID: "marks.clear"))
            XCTAssertNil(model.inPoint)
            XCTAssertTrue(model.perform(actionID: "markers.add", argument: .text("Here")))
            XCTAssertEqual(model.project.markers.map(\.name), ["Here"])
            XCTAssertTrue(model.perform(actionID: "markers.remove"))
            XCTAssertTrue(model.project.markers.isEmpty)
            model.undo()
            XCTAssertEqual(model.project.markers.count, 1)

            // An effect preset on the selected clip is one undo step.
            let effects = model.selectedClip?.effects.count ?? 0
            XCTAssertTrue(model.perform(actionID: "effects.preset.glitchHit"))
            XCTAssertGreaterThan(model.selectedClip?.effects.count ?? 0, effects)
            model.undo()
            XCTAssertEqual(model.selectedClip?.effects.count, effects)

            // Next Edit visits all tracks. The yellow overlay begins before the first V1 cut.
            XCTAssertEqual(model.project.videoTracks.dropFirst().first?.clips.first?.start, Time(seconds: 2))
            XCTAssertTrue(model.perform(actionID: "playback.nextEdit"))
            XCTAssertEqual(model.player.time, Time(seconds: 2))
            XCTAssertTrue(model.perform(actionID: "playback.nextEdit"))
            XCTAssertEqual(model.player.time, Time(seconds: 3))
            XCTAssertTrue(model.perform(actionID: "playback.stepForward", argument: .integer(3)))
            XCTAssertEqual(model.player.time, Time(seconds: 3) + Time(flicks: 3 * model.project.settings.frameRate.frame.flicks))
        }
    }

    func testInterfaceActionsAskTheScreens() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            var asked: [String] = []
            let watch = model.interfaceRequests.sink { asked.append($0.actionID) }
            XCTAssertTrue(model.perform(actionID: "file.export"))
            XCTAssertTrue(model.perform(actionID: "view.zoomIn"))
            XCTAssertEqual(asked, ["file.export", "view.zoomIn"])
            watch.cancel()
        }
    }

    func testKeysFindTheirActions() async throws {
        let model = try await openDemo()
        await MainActor.run {
            defer { model.close() }
            XCTAssertEqual(model.action(forKey: "k", modifiers: .command)?.id, "edit.split")
            XCTAssertEqual(model.action(forKey: "l")?.id, "playback.shuttleForward")
            XCTAssertEqual(model.action(forKey: "leftArrow")?.id, "playback.stepBackward")
            XCTAssertEqual(model.action(forKey: "Z", modifiers: .command)?.id, "edit.redo")
            XCTAssertNotNil(model.shortcut(for: "marks.in"))
            XCTAssertFalse(model.keyCommands(action: #selector(UIResponder.becomeFirstResponder)).isEmpty)
        }
    }

    func testShortcutSettingsSaveAndReset() throws {
        let suite = "shortcut-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = ShortcutSettings(defaults: defaults)
        XCTAssertThrowsError(try settings.set(KeyShortcut("i"), for: "edit.razor"))
        XCTAssertEqual(try settings.set(KeyShortcut("i"), for: "edit.razor", replacing: true), ["marks.in"])
        XCTAssertNotNil(defaults.data(forKey: ShortcutSettings.defaultsKey))

        // A new settings object reads it back.
        let again = ShortcutSettings(defaults: defaults)
        XCTAssertEqual(again.actionID(for: KeyShortcut("i")), "edit.razor")
        XCTAssertNil(again.shortcut(for: "marks.in"))

        again.resetAll()
        XCTAssertNil(defaults.data(forKey: ShortcutSettings.defaultsKey))
        XCTAssertEqual(again.actionID(for: KeyShortcut("i")), "marks.in")
    }
}
