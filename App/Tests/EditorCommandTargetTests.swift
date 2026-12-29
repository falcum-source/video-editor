import EditorCore
import XCTest
@testable import Editor

final class EditorCommandTargetTests: XCTestCase {
    func testDetachedWindowOnlyAcceptsHistoryEvenForRemappedKeys() {
        let actions = ActionSpec.all.map(\.id)
        XCTAssertTrue(actions.allSatisfy(EditorCommandScope.sequence.accepts))
        XCTAssertEqual(Set(actions.filter(EditorCommandScope.inspector.accepts)), ["edit.undo", "edit.redo"])
        XCTAssertFalse(EditorCommandScope.inspector.accepts("media.paste"))
    }

    func testGoToTimeSurvivesOnlyNewFileDetails() throws {
        let owner = NSObject(), other = NSObject()
        let movie = MediaItem(name: "Movie", kind: .video, fileName: "movie.mp4", duration: Time(seconds: 4))
        let sound = MediaItem(name: "Music", kind: .audio, fileName: "music.m4a", duration: movie.duration)
        var project = Project(name: "Cut")
        project.media = [movie, sound]
        let clip = try project.append(media: movie.id, toTrack: project.videoTracks[0].id)
        try project.setNotes("Wide shot", of: movie.id)
        func target(_ edit: Project, editor: NSObject = owner, path: [UUID] = [],
                    selected: UUID? = nil) -> EditorCommandTarget {
            EditorCommandTarget(editor: ObjectIdentifier(editor), project: edit, path: path,
                                primary: selected, selection: [])
        }
        let captured = target(project)
        project.setDetails(MediaDetails(videoCodec: "H.264"), of: movie.id)
        project.setDetails(MediaDetails(audioCodec: "AAC"), of: sound.id)
        let scanned = target(project)
        XCTAssertTrue(project.problems().isEmpty)
        XCTAssertNotEqual(captured, scanned)
        XCTAssertTrue(captured.matchesForSeek(scanned))
        XCTAssertFalse(scanned.matchesForSeek(captured))
        XCTAssertFalse(captured.matchesForSeek(target(project, editor: other)))
        XCTAssertFalse(captured.matchesForSeek(target(project, path: [UUID()])))
        XCTAssertFalse(captured.matchesForSeek(target(project, selected: clip.id)))
        var changed = project
        try changed.setNotes("New take", of: movie.id)
        XCTAssertFalse(captured.matchesForSeek(target(changed)))
        changed = project
        changed.setDetails(MediaDetails(videoCodec: "HEVC"), of: movie.id)
        XCTAssertFalse(scanned.matchesForSeek(target(changed)))
        try project.split(clip.id, at: Time(seconds: 1))
        XCTAssertFalse(captured.matchesForSeek(target(project)))
    }

    func testPaletteDismissalOrPasteCannotRetargetAnEdit() {
        let first = NSObject(), other = NSObject()
        let a = UUID(), b = UUID(), nested = UUID()
        let initial = Project(name: "Shared")
        func target(editor: NSObject = first, project: Project = initial, path: [UUID] = [],
                    primary: UUID = a, selection: Set<UUID> = [a, b]) -> EditorCommandTarget {
            EditorCommandTarget(editor: ObjectIdentifier(editor), project: project, path: path,
                                primary: primary, selection: selection)
        }
        let captured = target()
        XCTAssertEqual(captured, target(selection: [b, a]))
        XCTAssertNotEqual(captured, target(editor: other))
        XCTAssertNotEqual(captured, target(path: [nested]))
        XCTAssertNotEqual(captured, target(primary: b))
        XCTAssertNotEqual(captured, target(selection: [a]))
        var edited = initial
        edited.masterVolume = 0.5
        XCTAssertNotEqual(captured, target(project: edited))
    }
}
