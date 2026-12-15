import EditorCore
import XCTest
@testable import Editor

final class CaptionInputsTests: XCTestCase {
    func testOpeningBinDetailsDuringRecognitionKeepsTheSameRecording() throws {
        var original = Project(name: "Interview")
        let item = MediaItem(name: "Guest", kind: .audio, fileName: "voice.wav",
                             duration: Time(seconds: 10), hasAudio: true)
        original.media = [item, MediaItem(name: "Other", kind: .audio, fileName: "other.wav",
                                          duration: Time(seconds: 3), hasAudio: true)]
        _ = try original.insert(media: item.id, inTrack: original.audioTracks[0].id, at: .zero)
        var filled = original
        filled.media[0].frameRate = .fps60
        filled.media[1].audioStreams = [MediaAudioStream(index: 0)]
        XCTAssertTrue(CaptionInputs.match(filled, original))
        var changed = filled
        changed.media[0].audioStreams = filled.media[1].audioStreams
        XCTAssertFalse(CaptionInputs.match(changed, original))
        changed = filled
        changed.media[0].fileName = "replacement.wav"
        XCTAssertFalse(CaptionInputs.match(changed, original))
        changed = filled
        changed.masterVolume = 0
        XCTAssertFalse(CaptionInputs.match(changed, original))
        changed = filled
        changed.tracks.removeLast()
        XCTAssertFalse(CaptionInputs.match(changed, original))
    }
}
