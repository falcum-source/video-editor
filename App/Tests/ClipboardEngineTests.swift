import EditorCore
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Editor

/// Copy, cut and paste of clips, several selected clips, groups and paste attributes on a real model
/// (EditorModel+Clipboard.swift). A named pasteboard of the test's own keeps the device's clipboard alone.
final class ClipboardEngineTests: XCTestCase {
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())
    private var pasteboard: UIPasteboard!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("clipboard-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        pasteboard = try XCTUnwrap(UIPasteboard(name: UIPasteboard.Name("clipboard-tests-" + UUID().uuidString), create: true))
    }

    override func tearDownWithError() throws {
        if let pasteboard { UIPasteboard.remove(withName: pasteboard.name) }
        try? FileManager.default.removeItem(at: root)
    }

    private func openDemo(_ store: ProjectStore) async throws -> EditorModel {
        let project = try await SampleMedia.makeDemoProject(in: store)
        let model = await MainActor.run { EditorModel(project: project, store: store) }
        await model.open()
        return model
    }

    private func makeStore() -> ProjectStore { ProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true)) }

    func testCopyAndPasteOnTheSameTimeline() async throws {
        let model = try await openDemo(makeStore())
        let v1 = await MainActor.run { model.project.videoTracks[0].id }
        func clips() -> [Clip] { model.project.track(v1)?.clips ?? [] }
        let first = await MainActor.run { () -> Clip in
            let first = clips()[0]
            model.select(first.id)
            XCTAssertFalse(model.canPasteClips(from: pasteboard))
            XCTAssertTrue(model.copySelection(to: pasteboard))
            XCTAssertTrue(model.canPasteClips(from: pasteboard))
            return first
        }
        let board = await MainActor.run { model.clipboardContents(from: pasteboard) }
        XCTAssertEqual(board?.clipCount, 1)
        let pasted = await model.pasteClips(board, at: Time(seconds: 20))
        await MainActor.run {
            defer { model.close() }
            XCTAssertTrue(pasted)
            XCTAssertEqual(model.undoName, "Paste")
            XCTAssertEqual(clips().count, 4)
            XCTAssertEqual(clips().last?.start, Time(seconds: 20))
            XCTAssertNotEqual(clips().last?.id, first.id)
            XCTAssertEqual(model.selection, clips().last?.id)
            XCTAssertEqual(model.project.problems(), [])
            model.undo()
            XCTAssertEqual(clips().count, 3)
        }
    }

    func testPasteIntoAnotherProjectCopiesTheFiles() async throws {
        let store = makeStore()
        let a = try await openDemo(store)
        let b = try await openDemo(store)
        let board = await MainActor.run { () -> ClipClipboard? in
            // Everything on A's V1.
            a.select(a.project.videoTracks[0].clips.map(\.id))
            XCTAssertEqual(a.selectedIDs.count, 3)
            XCTAssertTrue(a.copySelection(to: pasteboard))
            return a.clipboardContents(from: pasteboard)
        }
        let copied = try XCTUnwrap(board)
        let sourceID = await MainActor.run { a.rootProject.id }
        XCTAssertEqual(copied.sourceProject, sourceID)
        let done = await b.pasteClips(copied, at: Time(seconds: 30))
        await MainActor.run {
            defer { a.close(); b.close() }
            XCTAssertTrue(done)
            XCTAssertEqual(b.project.problems(), [])
            for item in copied.mediaWithFiles {
                XCTAssertNotNil(b.rootProject.mediaItem(item.id))
                XCTAssertTrue(FileManager.default.fileExists(atPath: b.library.url(item).path), item.name)
            }
            XCTAssertEqual(b.project.videoTracks[0].clips.count, 6)
        }
    }

    @MainActor
    func testOfflineCompoundPasteRenewsInnerClipsOnceAndKeepsMediaRelinkable() async throws {
        let store = makeStore()
        var source = try store.create(name: "Offline")
        let item = MediaItem(name: "Camera", kind: .video, fileName: "missing.mov", duration: Time(seconds: 3),
                             width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        source.media = [item]
        let video = try source.insert(media: item.id, inTrack: source.videoTracks[0].id, at: .zero)
        let audio = try XCTUnwrap(source.linkedSound(of: video))
        let effect = try source.addEffect(.gaussianBlur, to: video.id)
        let compound = try source.nest(clipIDs: [video.id])
        let sequence = try XCTUnwrap(source.clip(compound)?.mediaID)
        let board = try ClipClipboard.decode(source.copy(clips: [compound]).encoded())
        let target = try store.create(name: "Target")
        let model = EditorModel(project: target, store: store)
        defer {
            model.close()
            model.versionKeeper.flush()
            store.thumbnailer.cancel(target.id)
        }

        let pasted = await model.pasteClips(board, at: .zero)
        XCTAssertTrue(pasted)
        XCTAssertEqual(model.selectedClip?.mediaID, sequence)
        let missing = await model.missingMediaFiles()
        XCTAssertEqual(missing.map(\.id), [item.id])
        XCTAssertEqual(model.unlinkedMedia.map(\.id), [item.id])
        let inner = try XCTUnwrap(model.rootProject.focused(on: sequence))
        let picture = try XCTUnwrap(inner.videoTracks.first?.clips.first)
        let sound = try XCTUnwrap(inner.linkedSound(of: picture))
        XCTAssertNotEqual(picture.id, video.id)
        XCTAssertNotEqual(sound.id, audio.id)
        XCTAssertNotEqual(picture.linkID, video.linkID)
        XCTAssertEqual(picture.mediaID, item.id)
        XCTAssertEqual(sound.mediaID, item.id)
        XCTAssertEqual(picture.effects.first?.kind, .gaussianBlur)
        XCTAssertNotEqual(picture.effects.first?.id, effect.id)

        // A second use of the same sequence must keep its inner edit targets.
        let again = await model.pasteClips(board, at: item.duration)
        XCTAssertTrue(again)
        XCTAssertEqual(model.rootProject.nested.count, 1)
        XCTAssertEqual(model.rootProject.focused(on: sequence)?.clip(picture.id), picture)
        var replacement = item
        replacement.fileName = "online.mov"
        let (linked, _) = try await EditorModel.relinkProposal(model.rootProject, mediaID: item.id,
                                                               file: replacement, start: nil)
        XCTAssertTrue(linked.unlinkedMedia.isEmpty)
        XCTAssertEqual(linked.focused(on: sequence)?.linkedSound(of: picture)?.id, sound.id)
        XCTAssertEqual(linked.problems(), [])
        model.undo()
        model.undo()
        XCTAssertEqual(model.rootProject, target)
    }

    @MainActor
    func testLockedTargetRejectsPasteWithoutKeepingTheCopiedFile() async throws {
        let store = makeStore()
        var source = try store.create(name: "From")
        let media = MediaItem(name: "Poster", kind: .image, fileName: "poster.png", duration: .zero)
        source.media = [media]
        let picture = try source.insert(media: media.id, inTrack: source.videoTracks[0].id, at: .zero)
        let board = try source.copy(clips: [picture.id])
        let original = store.mediaFolder(source.id).appendingPathComponent(media.fileName)
        try Data([1, 2, 3]).write(to: original)
        var target = try store.create(name: "To")
        target.tracks[0].locked = true
        try store.save(target)
        let model = try EditorModel(opening: target, store: store)
        defer { model.release() }
        let pasted = await model.pasteClips(board, at: .zero)
        XCTAssertFalse(pasted)
        XCTAssertFalse(model.isImporting)
        XCTAssertFalse(model.canUndo)
        XCTAssertEqual(model.rootProject, target)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.mediaFolder(target.id).path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), Data([1, 2, 3]))
    }

    @MainActor
    func testRetryAfterLockedPasteOpensOnlyTheSurvivingRecordingAndKeepsWords() async throws {
        let store = makeStore()
        var source = try store.create(name: "Source")
        let audio = MediaItem(name: "Interview", kind: .audio, fileName: "voice.m4a",
                              duration: Time(seconds: 1), hasAudio: true)
        source.media = [audio]
        try SampleMedia.makeTone(at: store.mediaFolder(source.id).appendingPathComponent(audio.fileName), seconds: 1)
        let selected = try source.insert(media: audio.id, inTrack: source.audioTracks[0].id, at: .zero)
        let board = try source.copy(clips: [selected.id])
        var target = try store.create(name: "Target")
        let index = try XCTUnwrap(target.tracks.firstIndex { $0.kind == .audio })
        target.tracks[index].locked = true
        try store.save(target)
        let model = try EditorModel(opening: target, store: store)
        defer { model.release() }
        let failed = await model.pasteClips(board, at: .zero)
        XCTAssertFalse(failed)
        XCTAssertNil(model.library.entry(audio.id))
        XCTAssertFalse(model.canUndo)
        XCTAssertTrue(model.edit("Unlock") { $0.tracks[index].locked = false })
        let pasted = await model.pasteClips(board, at: .zero)
        XCTAssertTrue(pasted)
        let item = try XCTUnwrap(model.rootProject.mediaItem(audio.id))
        let expected = await MediaFileIdentity.read(model.library.url(item))
        XCTAssertNotNil(expected)
        XCTAssertEqual(model.library.entry(audio.id)?.fileIdentity, expected)
        let word = TranscriptWord(text: "Updated", start: .zero, duration: audio.duration, speaker: 0)
        let transcript = Transcript(mediaID: audio.id, locale: "en", words: [word], speakers: ["Kai"])
        try model.transcripts.save(transcript, streams: [0])
        model.undo()
        XCTAssertNil(model.rootProject.mediaItem(audio.id))
        model.redo()
        XCTAssertEqual(model.rootProject.mediaItem(audio.id), item)
        XCTAssertEqual(model.transcripts.transcript(audio.id), transcript)
        XCTAssertEqual(model.transcripts.sourceStreams(audio.id), [0])
    }

    @MainActor
    func testPasteProviderCannotOverwriteANewPlayheadPosition() async throws {
        let model = try await openDemo(makeStore())
        defer { model.close() }
        let before = model.rootProject
        let first = try XCTUnwrap(before.videoTracks.first?.clips.first)
        let data = try before.copy(clips: [first.id]).encoded()
        model.player.seek(to: .zero)
        let newTime = Time(seconds: 1)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: ClipClipboard.typeIdentifier, visibility: .ownProcess) { done in
            Task { @MainActor in
                model.player.seek(to: newTime)
                done(data, nil)
            }
            return nil
        }
        _ = await model.pasteMedia([provider])
        XCTAssertEqual(model.player.time, newTime)
        XCTAssertEqual(model.rootProject, before)
        XCTAssertTrue(model.message?.contains("timeline changed") == true)
    }

    @MainActor
    func testWindowDropCannotLandInSequenceOpenedDuringProviderRead() async throws {
        let store = makeStore()
        var source = try store.create(name: "From")
        let media = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: Time(seconds: 2))
        source.media = [media]
        let picture = try source.insert(media: media.id, inTrack: source.videoTracks[0].id, at: .zero)
        let bytes = try source.copy(clips: [picture.id]).encoded()
        var target = try store.create(name: "To")
        let sequence = try target.newSequence(name: "Other timeline")
        try store.save(target)
        let model = try EditorModel(opening: target, store: store)
        defer { model.release() }
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: ClipClipboard.typeIdentifier, visibility: .ownProcess) { done in
            Task { @MainActor in
                XCTAssertTrue(model.openSequence(sequence))
                done(bytes, nil)
            }
            return nil
        }
        _ = await model.importDropped([provider], at: .zero, track: nil)
        XCTAssertEqual(model.timelinePath, [sequence])
        XCTAssertEqual(model.rootProject, target)
        XCTAssertTrue(model.message?.contains("timeline changed") == true)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor
    func testMarqueeAndSelectAllKeepTimelineOrderAndDiscardRemovedClips() throws {
        var project = Project(name: "Selection")
        let item = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: Time(seconds: 1),
                             width: 1280, height: 720, frameRate: .fps30, hasAudio: true)
        project.media = [item]
        let track = project.videoTracks[0].id
        for i in 0..<120 {
            try project.insert(media: item.id, inTrack: track, at: Time(seconds: Double(i)), linkSound: i % 3 == 0)
        }
        let ids = project.tracks.flatMap { $0.clips.map(\.id) }
        try project.group([ids[3], ids[4]])
        let model = EditorModel(project: project, store: makeStore(), exportOnly: true)
        defer { model.release() }

        let sound = try XCTUnwrap(project.audioTracks[0].clips.first)
        for id in [ids[0], sound.id] {
            model.select(id)
            XCTAssertEqual(model.selection, id)
            XCTAssertEqual(model.selectedIDs, [ids[0], sound.id])
        }
        model.select(ids[4])
        XCTAssertEqual(model.selectedIDs, project.selectionClosure([ids[4]]))
        let request = [UUID(), ids[17], ids[17], ids[6], ids[5], ids[4], ids[3], UUID()]
        model.select(request)
        XCTAssertEqual(model.selection, ids[17])
        XCTAssertEqual(model.selectedClipIDs, [ids[17], ids[6], ids[5], ids[4], ids[3]])
        XCTAssertEqual(model.selectedIDs, project.selectionClosure(request))

        model.selectAll()
        XCTAssertEqual(model.selection, ids.first)
        XCTAssertEqual(model.selectedIDs, ids)
        // A stale ID can temporarily leave the count unchanged while a clip is missing.
        model.selectedClipIDs.remove(ids[2])
        model.selectedClipIDs.insert(UUID())
        XCTAssertEqual(model.selectedIDs, ids.filter { $0 != ids[2] })
        model.selectAll()
        XCTAssertTrue(model.edit("Remove secondary") { try $0.remove(ids[2]) })
        XCTAssertEqual(model.selection, ids.first)
        XCTAssertEqual(model.selectedClipIDs, Set(ids).subtracting([ids[2]]))
        XCTAssertTrue(model.edit("Remove primary") { try $0.remove(ids[0]) })
        XCTAssertNil(model.selection)
        XCTAssertTrue(model.selectedClipIDs.isEmpty)
        XCTAssertTrue(model.selectedIDs.isEmpty)
        XCTAssertEqual(model.project.problems(), [])
    }

    func testSeveralSelectedClipsGroupDeleteAndDuplicate() async throws {
        let model = try await openDemo(makeStore())
        await MainActor.run {
            defer { model.close() }
            let v1 = model.project.videoTracks[0].clips, v2 = model.project.videoTracks[1].clips
            // Tap one, then Shift-tap another.
            model.select(v1[0].id)
            model.select(v2[0].id, extending: true)
            XCTAssertEqual(Set(model.selectedIDs), [v1[0].id, v2[0].id])
            XCTAssertEqual(model.selection, v2[0].id)
            XCTAssertTrue(model.canGroupSelection)
            XCTAssertTrue(model.perform(actionID: "edit.group"))
            XCTAssertTrue(model.selectionIsGrouped)
            // Tapping one clip of a group shows the whole group selected.
            model.select(v1[0].id)
            XCTAssertEqual(Set(model.selectedIDs), [v1[0].id, v2[0].id])
            // Duplicate: copies right after them.
            XCTAssertTrue(model.perform(actionID: "edit.duplicate"))
            XCTAssertEqual(model.undoName, "Duplicate")
            XCTAssertEqual(model.project.problems(), [])
            model.undo()
            // Delete takes the whole group.
            model.select(v2[0].id)
            XCTAssertTrue(model.perform(actionID: "edit.delete"))
            XCTAssertNil(model.project.clip(v1[0].id))
            XCTAssertNil(model.project.clip(v2[0].id))
            XCTAssertTrue(model.selectedIDs.isEmpty)
            model.undo()
            model.select(v1[0].id)
            XCTAssertTrue(model.perform(actionID: "edit.ungroup"))
            XCTAssertEqual(model.selectedIDs, [v1[0].id])
            // Select all, deselect.
            XCTAssertTrue(model.perform(actionID: "edit.selectAll"))
            XCTAssertEqual(model.selectedIDs.count, model.project.tracks.flatMap(\.clips).count)
            XCTAssertTrue(model.perform(actionID: "edit.deselect"))
            XCTAssertTrue(model.selectedIDs.isEmpty)
        }
    }

    func testPasteAttributes() async throws {
        let model = try await openDemo(makeStore())
        await MainActor.run {
            defer { model.close() }
            let v1 = model.project.videoTracks[0].clips
            model.select(v1[0].id)
            model.adjustSelection("Move") { $0.transform.x = 0.3; $0.color.exposure = 1 }
            XCTAssertTrue(model.copySelection(to: pasteboard))
            // The clipboard of this test isn't the general one: paste attributes from it through Core.
            guard let board = model.clipboardContents(from: pasteboard) else { return XCTFail("no clips") }
            XCTAssertTrue(board.attributesSet.isSuperset(of: [.motion, .color]))
            model.select(v1[1].id)
            model.select(v1[2].id, extending: true)
            let targets = model.selectedIDs
            XCTAssertEqual(Set(targets), [v1[1].id, v1[2].id])
            XCTAssertTrue(model.edit("Paste attributes") { try $0.pasteAttributes(.motion, from: board, to: targets) })
            XCTAssertEqual(model.project.clip(v1[1].id)?.transform.x, 0.3)
            XCTAssertEqual(model.project.clip(v1[2].id)?.transform.x, 0.3)
            XCTAssertEqual(model.project.clip(v1[2].id)?.color.exposure, 0)
            XCTAssertTrue(model.removeAttributes(.motion))
            XCTAssertEqual(model.project.clip(v1[1].id)?.transform.x, 0)
            XCTAssertEqual(model.undoName, "Remove attributes")
        }
    }

    func testClipsArePasteableTypes() {
        XCTAssertTrue(EditorModel.pasteableTypeIdentifiers.contains(ClipClipboard.typeIdentifier))
        XCTAssertEqual(UTType.destinovaClips.identifier, ClipClipboard.typeIdentifier)
    }
}
