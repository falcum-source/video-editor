import EditorCore
import XCTest
@testable import Editor

final class VoiceOverPlacementTests: XCTestCase {
    private func take(_ number: Int) -> MediaItem {
        var file = MediaItem(name: "Voice-over \(number)", kind: .audio, fileName: "\(number).m4a",
                             duration: Time(seconds: 1.04), hasAudio: true)
        file.audioStreams = [MediaAudioStream(index: 0, trackID: 17, channels: 1)]
        return file
    }

    func testNewPlayerCannotTakeAudioSessionFromRecording() {
        let session = VoiceOverSession()
        let first = UUID(), second = UUID()
        var resets = 0
        XCTAssertTrue(session.claim(first))
        session.whenIdle { resets += 1 }
        XCTAssertFalse(session.claim(second))
        session.release(second)
        session.whenIdle { resets += 1 }
        XCTAssertEqual(resets, 0)
        session.release(first)
        XCTAssertTrue(session.claim(second))
        session.release(first)
        session.whenIdle { resets += 1 }
        XCTAssertEqual(resets, 0)
        session.release(second)
        session.whenIdle { resets += 1 }
        XCTAssertEqual(resets, 1)
    }

    func testAvoidsMutedLockedAndOccupiedTracksWithoutMovingOrCuttingAnything() throws {
        var p = Project(name: "Commentary")
        let old = take(1)
        p.media = [old]
        let blocked = Clip(mediaID: old.id, start: Time(seconds: 1), duration: Time(seconds: 1))
        var locked = Track(kind: .audio, name: "Locked")
        locked.locked = true
        var down = Track(kind: .audio, name: "Fader down")
        down.volume = 0
        let audible = Track(kind: .audio, name: "Audible")
        p.tracks = [Track(kind: .audio, name: "Muted", muted: true), locked, down,
                    Track(kind: .audio, name: "Occupied", clips: [blocked]), audible]
        let new = take(2)
        let placement = VoiceOverPlacement(start: Time(seconds: 1.018), sequence: nil)
        let before = p
        var history = History(p)
        let result = try history.perform("Record voice-over") { try placement.insert(new, into: &$0) }
        XCTAssertEqual(result, .placed)
        let project = history.project
        XCTAssertEqual(project.tracks.dropLast(), before.tracks.dropLast())
        let inserted = try XCTUnwrap(project.track(audible.id)?.clips.first)
        XCTAssertEqual(inserted.start, project.settings.frameRate.snap(placement.start))
        XCTAssertEqual(inserted.duration, project.settings.frameRate.floor(new.duration))
        XCTAssertEqual(project.mediaItem(inserted.mediaID)?.audioStreams, new.audioStreams)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, before)
        XCTAssertFalse(history.canUndo)
        XCTAssertTrue(history.redo())
        XCTAssertEqual(history.project, project)
    }

    func testCompletingInAnotherSequenceKeepsOriginalTakeAndMainTimelineSeparate() throws {
        var root = Project(name: "Interview")
        let original = try root.newSequence(name: "Original")
        let other = try root.newSequence(name: "Other")
        let main = root.tracks
        let untouched = root.nestedSequence(other)
        let placement = VoiceOverPlacement(start: Time(seconds: 3), sequence: original)
        let item = take(1)
        XCTAssertEqual(try placement.insert(item, into: &root), .placed)
        XCTAssertEqual(root.tracks, main)
        XCTAssertEqual(root.nestedSequence(other), untouched)
        let recorded = try XCTUnwrap(root.nestedSequence(original)?.tracks.flatMap(\.clips).first)
        XCTAssertEqual(recorded.mediaID, item.id)
        XCTAssertEqual(recorded.start, placement.start)
        let missing = VoiceOverPlacement(start: .zero, sequence: UUID())
        let extra = take(2)
        XCTAssertEqual(try missing.insert(extra, into: &root), .binOnly)
        XCTAssertEqual(root.mediaItem(extra.id), extra)
        XCTAssertEqual(root.tracks, main)
    }

    func testFadersMustOpenTogetherDuringTheTake() throws {
        for overlap in [false, true] {
            var p = Project(name: "Commentary")
            let first = p.audioTracks[0].id
            let second = p.addTrack(.audio)
            let bus = p.addSubmix(name: "Voice")
            try p.setTrackOutput(first, to: bus.id)
            let t = Time(seconds: 0.5)
            let end = Time(seconds: 1)
            try p.setMixAutomation([(.zero, 1), (overlap ? end : t, 0)], parameter: .volume, strip: .track(first))
            try p.setMixAutomation([(overlap ? .zero : t, 0), (end, 1)], parameter: .volume, strip: .submix(bus.id))
            let mix = p.mix
            let take = take(1)
            let place = VoiceOverPlacement(start: .zero, sequence: nil)
            XCTAssertEqual(try place.insert(take, into: &p), .placed)
            XCTAssertEqual(p.track(overlap ? first : second)?.clips.first?.mediaID, take.id)
            XCTAssertTrue(p.track(overlap ? second : first)?.clips.isEmpty == true)
            XCTAssertEqual(p.mix, mix)
        }
    }

    func testPreFaderSendCanCarryTheTakeWhenTrackAutomationIsClosed() throws {
        var p = Project(name: "Commentary")
        let first = p.audioTracks[0].id
        let echo = p.addSubmix(name: "Monitors")
        try p.setMixAutomation([(.zero, 1), (Time(seconds: 1), 0)], parameter: .volume, strip: .track(first))
        _ = try p.addSend(from: first, to: echo.id, level: 1, preFader: true)
        let item = take(1)
        let place = VoiceOverPlacement(start: Time(seconds: 2), sequence: nil)
        XCTAssertEqual(try place.insert(item, into: &p), .placed)
        XCTAssertEqual(p.track(first)?.clips.first?.mediaID, item.id)
    }

    func testMasterOpeningAfterTheTakeStillReportsSilent() throws {
        var p = Project(name: "Commentary")
        try p.setMixAutomation([(Time(seconds: 4), 0), (Time(seconds: 5), 1)], parameter: .volume, strip: .master)
        let mix = p.mix
        let item = take(1)
        let place = VoiceOverPlacement(start: Time(seconds: 2), sequence: nil)
        XCTAssertEqual(try place.insert(item, into: &p), .silentMix)
        XCTAssertEqual(p.mix, mix)
        XCTAssertEqual(p.audioTracks.flatMap(\.clips).map(\.mediaID), [item.id])
    }

    func testSilentMasterDoesNotDiscardTheTakeOrChangeTheMix() throws {
        var p = Project(name: "Muted")
        p.masterVolume = 0
        let place = VoiceOverPlacement(start: .zero, sequence: nil)
        let media = take(1)
        XCTAssertEqual(try place.insert(media, into: &p), .silentMix)
        XCTAssertEqual(p.masterVolume, 0)
        XCTAssertEqual(p.audioTracks.flatMap(\.clips).map(\.mediaID), [media.id])
    }

    func testImportedVoiceOverNamesCannotOverflowOrReuseNumbers() {
        var p = Project(name: "Voice")
        p.media = [take(1), take(3)]
        XCTAssertEqual(VoiceOverPlacement.nextName(in: p), "Voice-over 4")
        p.media.append(take(Int.max))
        XCTAssertEqual(VoiceOverPlacement.nextName(in: p), "Voice-over 2")
    }
}
