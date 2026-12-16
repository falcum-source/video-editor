import EditorCore
import XCTest
@testable import Editor

final class NoiseLearningTargetTests: XCTestCase {
    private let profile = NoiseProfile(sampleRate: 48_000, frameSize: 1024, power: Array(repeating: 0.0001, count: 513))

    private func session() throws -> (Project, Clip, Clip) {
        var project = Project(name: "Room tone")
        var item = MediaItem(name: "Voice", kind: .video, fileName: "voice.mov", duration: Time(seconds: 6),
                             width: 1920, height: 1080, frameRate: .fps60, hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, name: "Game"), MediaAudioStream(index: 1, name: "Mic")]
        project.media = [item]
        let video = try project.insert(media: item.id, inTrack: project.tracks[0].id, at: .zero, streams: .separate)
        let mic = try XCTUnwrap(project.audioTracks.flatMap(\.clips).first { $0.audioStreamIndex == 1 })
        return (project, video, mic)
    }

    func testOpeningMediaCanFinishDuringMeasurementAndNoiseLearning() throws {
        var (original, _, mic) = try session()
        original.media[0].width = 0
        original.media[0].height = 0
        original.media[0].frameRate = nil
        let target = try XCTUnwrap(NoiseLearningTarget(original, clipID: mic.id))
        var current = original
        current.setDetails(MediaDetails(added: Date(), audioCodec: "AAC"), of: mic.mediaID)
        XCTAssertNotEqual(current, original)
        XCTAssertTrue(current.matchesLoudnessScan(original))
        current.media[0].width = 1920
        current.media[0].height = 1080
        current.media[0].frameRate = .fps60
        current.media[0].color = .sdr
        XCTAssertTrue(current.matchesLoudnessScan(original))
        XCTAssertTrue(target.matches(current))
        try target.apply(profile, to: &current)
        XCTAssertEqual(current.panel.entry(mic.mediaID)?.details?.audioCodec, "AAC")
        XCTAssertFalse(current.matchesLoudnessScan(original))
    }

    func testBackgroundDetailsCannotHideMixerOrNestedEdits() throws {
        var (original, _, mic) = try session()
        try original.nest(clipIDs: [mic.id])
        var current = original
        current.setDetails(MediaDetails(audioCodec: "AAC"), of: mic.mediaID)
        XCTAssertTrue(current.matchesLoudnessScan(original))
        let sequence = try XCTUnwrap(current.nested.first)
        XCTAssertFalse(try XCTUnwrap(current.focused(on: sequence.id)).matchesLoudnessScan(original))
        let sound = try XCTUnwrap(sequence.tracks.firstIndex { $0.kind == .audio })
        current.nested[0].tracks[sound].muted.toggle()
        XCTAssertFalse(current.matchesLoudnessScan(original))
        current.nested = original.nested
        current.masterVolume = 0.3
        XCTAssertFalse(current.matchesLoudnessScan(original))
        current.masterVolume = original.masterVolume
        try current.setMixAutomation([(.zero, 1), (Time(seconds: 1), 0.2)], parameter: .volume, strip: .master)
        XCTAssertFalse(current.matchesLoudnessScan(original))
        current.mix = original.mix
        _ = try current.addMixEffect(.limiter, to: .master)
        XCTAssertFalse(current.matchesLoudnessScan(original))
    }

    func testScanPreservesBypassStrengthKeysMicAndUndo() throws {
        var (project, _, mic) = try session()
        let voice = try project.enhanceVoice(mic.id, strength: 0.4, mic: .deskMic)
        try project.setAudioEffectKeyframing(true, parameter: "strength", of: voice.id, in: mic.id, at: .zero)
        try project.setAudioEffectParameter("strength", of: voice.id, in: mic.id, to: 0.9, at: Time(seconds: 1))
        try project.setAudioEffectEnabled(voice.id, in: mic.id, false)
        _ = try project.addAudioEffect(.limiter, to: mic.id)
        let target = try XCTUnwrap(NoiseLearningTarget(project, clipID: mic.id))
        var expected = target.sound.audioEffects
        expected[0].noiseProfile = profile
        var history = History(project)
        try history.perform("Learn noise") { try target.apply(profile, to: &$0) }
        XCTAssertEqual(history.project.clip(mic.id)?.audioEffects, expected)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, project)
        XCTAssertFalse(history.canUndo)
        XCTAssertTrue(history.redo())
        XCTAssertEqual(history.project.clip(mic.id)?.audioEffects, expected)
    }

    func testChangedRecordingOrStackRejectsStaleScan() throws {
        let (original, _, mic) = try session()
        let target = try XCTUnwrap(NoiseLearningTarget(original, clipID: mic.id))
        for change in 0..<5 {
            var project = original
            switch change {
            case 0: project.media[0].fileName = "other.mov"
            case 1: project.tracks[2].clips[0].audioStream = 0
            case 2: _ = try project.split(mic.id, at: Time(seconds: 3))
            case 3: _ = try project.addAudioEffect(.denoise, to: mic.id)
            default: project.media[0].audioStreams?.swapAt(0, 1)
            }
            let edited = project
            XCTAssertFalse(project.matchesLoudnessScan(original))
            XCTAssertFalse(target.matches(project))
            XCTAssertThrowsError(try target.apply(profile, to: &project))
            XCTAssertEqual(project, edited)
        }
    }

    func testLinkedSourceCanLearnButMergedStreamsCannot() throws {
        var (project, video, mic) = try session()
        let target = try XCTUnwrap(NoiseLearningTarget(project, clipID: video.id))
        XCTAssertNotEqual(target.sound.id, video.id)
        _ = try project.addAudioEffect(.highPass, to: mic.id)
        try target.apply(profile, to: &project)
        XCTAssertEqual(project.clip(target.sound.id)?.audioEffects.first?.noiseProfile, profile)
        XCTAssertTrue(project.clip(video.id)?.audioEffects.isEmpty == true)
        let merged = try project.mergeAudioStreams(video.id)
        XCTAssertNil(NoiseLearningTarget(project, clipID: merged.id))
        XCTAssertNil(NoiseLearningTarget(project, clipID: video.id))
    }
}
