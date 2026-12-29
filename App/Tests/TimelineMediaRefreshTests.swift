import EditorCore
import UIKit
import XCTest
@testable import Editor

final class TimelineMediaRefreshTests: XCTestCase {
    @MainActor
    func testReopenedRecordingRefreshesMountedPictureAndSoundAfterDragging() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let duration = Time(seconds: 2)
        let item = MediaItem(name: "Game", kind: .video, fileName: "game.mov", duration: duration,
                             width: 1920, height: 1080, hasAudio: true)
        let music = MediaItem(name: "Song", kind: .audio, fileName: "song.wav", duration: duration, hasAudio: true)
        var project = Project(name: "Restore")
        project.media = [item, music]
        let picture = try project.insert(media: item.id, inTrack: project.videoTracks[0].id, at: .zero)
        let sound = try XCTUnwrap(project.linkedClips(of: picture.id).first { $0.id != picture.id })
        let song = try project.insert(media: music.id, inTrack: project.audioTracks[0].id, at: duration)
        let model = EditorModel(project: project, store: store, exportOnly: true)
        let other = EditorModel(project: project, store: store, exportOnly: true)
        defer { model.release(); other.release() }
        let surface = TimelineSurface(frame: CGRect(x: 0, y: 0, width: 900, height: 360))
        func mounted(in parent: UIView) -> [TimelineClip] {
            if let clip = parent as? TimelineClip { return [clip] }
            return parent.subviews.flatMap { mounted(in: $0) }
        }
        func view(_ clip: Clip) throws -> TimelineClip {
            try XCTUnwrap(mounted(in: surface).first { $0.accessibilityIdentifier == "editor.clip.\(clip.id)" })
        }
        surface.update(model)
        surface.layoutIfNeeded()
        // display() rebuilds the label and starts both media requests. A
        // sentinel makes a second display observable without timing an I/O.
        let video = try view(picture), audio = try view(sound), untouched = try view(song)
        for clip in [video, audio, untouched] { clip.accessibilityLabel = "previous" }
        let marker = try XCTUnwrap(model.addMarker(name: "Intro"))
        surface.update(model)
        surface.layoutIfNeeded()
        model.updateMarker(marker.id) { $0.name = "Opening" }
        XCTAssertTrue(model.edit("Set In") { $0.setInPoint(duration) })
        model.select(picture.id)
        surface.update(model)
        surface.layoutIfNeeded()
        for clip in [picture, sound, song] {
            XCTAssertEqual(try view(clip).accessibilityLabel, "previous")
        }
        XCTAssertTrue(video.isSelected)
        XCTAssertTrue(audio.isSelected)
        XCTAssertFalse(untouched.isSelected)

        var stale = item
        stale.fileName = "another.mov"
        model.waveforms.sourceReopened(stale)
        surface.layoutIfNeeded()
        XCTAssertEqual(video.accessibilityLabel, "previous")

        model.beginDrag()
        model.waveforms.sourceReopened(item)
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        XCTAssertEqual(video.accessibilityLabel, "previous")
        XCTAssertEqual(audio.accessibilityLabel, "previous")
        model.cancelDrag()
        surface.update(model)
        surface.layoutIfNeeded()
        XCTAssertNotEqual(video.accessibilityLabel, "previous")
        XCTAssertNotEqual(audio.accessibilityLabel, "previous")
        XCTAssertEqual(untouched.accessibilityLabel, "previous")

        surface.update(other)
        surface.layoutIfNeeded()
        let current = try view(picture)
        current.accessibilityLabel = "mounted"
        model.waveforms.sourceReopened(item)
        surface.layoutIfNeeded()
        XCTAssertEqual(current.accessibilityLabel, "mounted")
        let scroll = try XCTUnwrap(surface.subviews.compactMap { $0 as? UIScrollView }.first)
        surface.scrollViewWillBeginDragging(scroll)
        other.waveforms.sourceReopened(item)
        surface.layoutIfNeeded()
        XCTAssertEqual(current.accessibilityLabel, "mounted")
        surface.scrollViewDidEndDragging(scroll, willDecelerate: false)
        surface.layoutIfNeeded()
        XCTAssertNotEqual(current.accessibilityLabel, "mounted")
    }
}
