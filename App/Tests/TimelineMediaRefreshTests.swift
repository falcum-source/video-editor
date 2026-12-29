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

    @MainActor
    func testSplitKeepsUnaffectedClipsMountedAndRefreshesTheChangedCut() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let duration = Time(seconds: 1)
        let item = MediaItem(name: "Scene", kind: .video, fileName: "scene.mov", duration: duration,
                             width: 1280, height: 720, hasAudio: false)
        var project = Project(name: "Split")
        project.media = [item]
        let track = project.videoTracks[0].id
        let first = try project.append(media: item.id, toTrack: track)
        let middle = try project.append(media: item.id, toTrack: track)
        let last = try project.append(media: item.id, toTrack: track)
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer { model.release() }
        let surface = TimelineSurface(frame: CGRect(x: 0, y: 0, width: 900, height: 360))
        func redraw() {
            surface.update(model)
            surface.layoutIfNeeded()
        }
        redraw()
        let scroll = try XCTUnwrap(surface.subviews.compactMap { $0 as? UIScrollView }.first)
        func view(_ clip: Clip) throws -> TimelineClip {
            try XCTUnwrap(scroll.subviews.compactMap { $0 as? TimelineClip }
                .first { $0.accessibilityIdentifier == "editor.clip.\(clip.id)" })
        }
        // display() sets the label when it restarts thumbnail and waveform requests.
        for clip in [first, middle, last] { try view(clip).accessibilityLabel = "mounted" }
        XCTAssertTrue(model.edit("Split") { _ = try $0.split(middle.id, at: Time(seconds: 1.8)) })
        model.select(last.id)
        redraw()
        XCTAssertTrue(try view(last).isSelected)
        XCTAssertNotEqual(try view(middle).accessibilityLabel, "mounted")
        for clip in [first, last] { XCTAssertEqual(try view(clip).accessibilityLabel, "mounted") }
        model.select(nil)
        redraw()
        let buttons = scroll.subviews.compactMap { $0 as? UIButton }.filter { !$0.isHidden }
        XCTAssertEqual(buttons.count, 3)
        // The two cuts around the final six frames are closer than a button width.
        for button in buttons {
            let point = scroll.convert(button.center, to: surface)
            XCTAssertTrue(surface.hitTest(point, with: nil) === button)
        }
        model.undo()
        redraw()
        for clip in [first, last] { XCTAssertEqual(try view(clip).accessibilityLabel, "mounted") }

        let button = "timeline.cut.\(last.id)"
        XCTAssertTrue(scroll.subviews.contains { $0.accessibilityIdentifier == button })
        XCTAssertTrue(model.edit("Trim") { _ = try $0.trimEnd(middle.id, to: Time(seconds: 1.8)) })
        redraw()
        XCTAssertFalse(scroll.subviews.contains { $0.accessibilityIdentifier == button })
        XCTAssertNotEqual(try view(last).accessibilityLabel, "mounted")
        XCTAssertEqual(try view(first).accessibilityLabel, "mounted")
    }

    @MainActor
    func testSplitTailAndGapHitsIgnoreClipMountOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rate = FrameRate.fps60
        let item = MediaItem(name: "Scene", kind: .video, fileName: "scene.mov", duration: rate.time(ofFrame: 2),
                             width: 1280, height: 720, hasAudio: false)
        var project = Project(name: "Brief cut", settings: ProjectSettings(frameRate: rate))
        project.media = [item]
        let track = project.videoTracks[0].id
        let first = try project.append(media: item.id, toTrack: track)
        _ = try project.insert(media: item.id, inTrack: track, at: rate.time(ofFrame: 8))
        let model = EditorModel(project: project, store: ProjectStore(root: root), exportOnly: true)
        defer { model.release() }
        let surface = TimelineSurface(frame: CGRect(x: 0, y: 0, width: 390, height: 276))
        let zoom = TimelineZoom()
        zoom.lastScale = 30 // Half a point per frame, drawn at a one-point minimum.
        surface.attach(zoom)
        surface.update(model)
        surface.layoutIfNeeded()
        XCTAssertTrue(model.edit("Split") { _ = try $0.split(first.id, at: rate.frame) })
        surface.update(model)
        surface.layoutIfNeeded()
        let scroll = try XCTUnwrap(surface.subviews.compactMap { $0 as? UIScrollView }.first)
        let clips = scroll.subviews.compactMap { $0 as? TimelineClip }.sorted { $0.frame.minX < $1.frame.minX }
        guard clips.count == 3 else { return XCTFail("Expected both halves and the later clip.") }
        let tail = clips[1]
        let y = tail.frame.maxY - 8 // Below the transition button.
        let overlap = CGPoint(x: tail.frame.minX + 0.25, y: y)
        XCTAssertTrue(clips[0].frame.contains(overlap))
        XCTAssertTrue(scroll.hitTest(overlap, with: nil) === tail)
        let midpoint = CGPoint(x: (tail.frame.midX + clips[2].frame.midX) / 2, y: y)
        XCTAssertTrue(scroll.hitTest(midpoint, with: nil) === tail)
    }
}
