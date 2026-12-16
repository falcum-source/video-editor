import EditorCore
import XCTest
@testable import Editor

final class GameDialogueSpeechTests: XCTestCase {
    private let rate = 16_000.0

    private func word(_ start: Double, _ duration: Double, _ score: Double) -> TranscribedWord {
        TranscribedWord(text: "DÉJÀ VU...", start: Time(seconds: start), duration: Time(seconds: duration),
                        confidence: score, speaker: 4)
    }

    private func voice(_ range: Range<Int>, gain: Double = 0.1, hz: Double = 425) -> [Float] {
        (0..<Int(rate)).map { i in
            range.contains(i) ? Float(gain * sin(2 * Double.pi * hz * Double(i) / rate)) : 0
        }
    }

    func testSilenceCannotBeTaggedEvenWithAHighScore() {
        let words = [word(0.1, 0.2, 1), word(0.56, 0.2, 0), word(0.88, 0.08, 1)]
        let pcm = voice(8_000..<12_000)
        XCTAssertEqual(GameDialogueSpeech.filter(words, samples: pcm, sampleRate: rate), [words[1]])
        XCTAssertTrue(GameDialogueSpeech.filter(words, samples: [Float](repeating: 0, count: pcm.count),
                                                sampleRate: rate).isEmpty)
    }

    func testAWordEntirelyInsideSilenceCannotBorrowThePreviousLine() {
        let words = [word(0.1, 0.3, 0.7), word(0.4, 0.3, 1)]
        XCTAssertEqual(GameDialogueSpeech.filter(words, samples: voice(1_600..<6_400), sampleRate: rate),
                       [words[0]])
    }

    func testQuietRecoveryAndUnreportedConfidenceKeepWordsAndSpeaker() {
        let words = [word(0.1, 0.2, 0), word(0.36, 0, 0), word(0.6, 0.12, 0.01)]
        XCTAssertEqual(GameDialogueSpeech.filter(words, samples: voice(0..<16_000, gain: 0.0005),
                                                 sampleRate: rate), words)
    }

    func testLowConfidenceOutsideSpeechBand() {
        let words = [word(0.1, 0.2, 0.01), word(0.6, 0.2, 0)]
        let pcm = voice(0..<16_000, hz: 7_900)
        XCTAssertEqual(GameDialogueSpeech.filter(words, samples: pcm, sampleRate: rate), [words[1]])
    }

    func testOnsetMovesPastLeadingSilenceAndPreservesEndAndText() {
        let words = [word(0.1, 0.4, 0.97)]
        XCTAssertEqual(GameDialogueSpeech.filter(words, samples: voice(4_800..<8_000), sampleRate: rate),
                       [word(0.3, 0.2, 0.97)])
    }

    func testMixedVoicesAreConsistentAcrossChunksAndLeaveManualIDsAlone() throws {
        var voices = GameDialogueVoices()
        var joined: [TranscribedWord] = []
        for i in 0..<12 {
            let offset = Time(seconds: Double(i))
            let word = TranscribedWord(text: "Hey!", start: Time(seconds: 0.15), duration: Time(seconds: 0.5))
            let pcm = voice(0..<16_000, hz: i.isMultiple(of: 2) ? 125 : 200)
            try voices.observe([word], samples: pcm, sampleRate: rate, offset: offset)
            var absolute = word
            absolute.start += offset
            joined.append(absolute)
        }
        joined.append(word(12, 0.3, 1))
        let labeled = try voices.assigning(joined)
        XCTAssertEqual(labeled.map(\.speaker), [0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 4])
        XCTAssertEqual(labeled.map(\.start), joined.map(\.start))
    }

    func testAmbiguousMixedWordsDoNotBorrowTheSameVoice() throws {
        var voices = GameDialogueVoices()
        let pcm = voice(0..<16_000, hz: 125)
        let local = TranscribedWord(text: "Here", start: .zero, duration: Time(seconds: 0.45))
        var words: [TranscribedWord] = []
        for i in 0..<8 {
            let time = Time(seconds: Double(i))
            try voices.observe([local], samples: pcm, sampleRate: rate, offset: time)
            var timed = local
            timed.start = time
            words.append(timed)
        }
        // Two hypotheses share one time range. A second overlap with a
        // preassigned word must preserve that speaker without extending it.
        words.insert(TranscribedWord(text: "There", start: .zero, duration: local.duration), at: 1)
        words.insert(word(1.05, 0.25, 0.9), at: 3)
        let result = try voices.assigning(words)
        XCTAssertEqual(result.prefix(4).map(\.speaker), [nil, nil, nil, 4])
        XCTAssertTrue(result.dropFirst(4).allSatisfy { $0.speaker == 0 })
    }

    func testRepeatedChunkDoesNotInventIndependentSpeakerEvidence() throws {
        var voices = GameDialogueVoices()
        let word = TranscribedWord(text: "Hi", start: .zero, duration: Time(seconds: 0.5))
        let pcm = voice(0..<16_000, hz: 160)
        for _ in 0..<8 {
            try voices.observe([word], samples: pcm, sampleRate: rate, offset: .zero)
        }
        XCTAssertNil(try voices.assigning([word]).first?.speaker)
    }

    func testAutomaticUsesOnlyAudibleTracksEvenWhenTheMicIsSilent() throws {
        let silent = [Float](repeating: 0, count: Int(rate))
        let streams = [voice(15_680..<16_000), silent, silent, silent]
        let selected = try GameDialogueSpeech.selection(count: 4, preferred: [1, 2, 3]) { index in
            var activity = GameDialogueSpeech.Activity(sampleRate: rate)
            return activity.add(streams[index]) || activity.audibleTail
        }
        XCTAssertEqual(selected, [0])
        var inspected: [Int] = []
        let microphones = try GameDialogueSpeech.selection(count: 4, preferred: [1, 2, 3]) { index in
            inspected.append(index)
            return index != 2
        }
        XCTAssertEqual(microphones, [1, 3])
        XCTAssertEqual(inspected, [1, 2, 3])
        XCTAssertEqual(try GameDialogueSpeech.selection(count: 4, preferred: [1, 3]) { _ in false }, [])
        XCTAssertThrowsError(try GameDialogueSpeech.selection(count: 4, preferred: [1]) { _ in throw CancellationError() })
    }

    func testNamedMasterIsRemovedOnlyWhenEveryMatchingStemHasSound() throws {
        let names = ["Game + Mic + Chat", "Game", "Host Mic", "Discord", "Commentary"]
        var inspected: [Int] = []
        let active = try GameDialogueSpeech.selection(count: 5, preferred: [0, 2, 3, 4], names: names) { i in
            inspected.append(i)
            return true
        }
        XCTAssertEqual(active, [1, 2, 3, 4])
        XCTAssertEqual(inspected.sorted(), [0, 1, 2, 3, 4])
        let silentGame = try GameDialogueSpeech.selection(count: 5, preferred: [0, 2, 3, 4], names: names) { $0 != 1 }
        XCTAssertEqual(silentGame, [0, 2, 3, 4])
        let silentChat = try GameDialogueSpeech.selection(count: 5, preferred: [0, 2, 3, 4], names: names) { $0 != 3 }
        XCTAssertEqual(silentChat, [0, 2, 4])
    }

    func testUnknownLabelsAndMissingStemsCannotRedirectAutomatic() throws {
        for name in ["Game chat", "Mix 1", "Microphone", "Remix", "Mastering", "Masterclass", "Team audio",
                     "Full mix (Mic + Discord + Guest)", "Mic + Chat + Music"] {
            let route = try GameDialogueSpeech.selection(count: 3, preferred: [0, 1, 2],
                                                         names: [name, "Mic", "Chat"]) { _ in true }
            XCTAssertEqual(route, [0, 1, 2], name)
        }
        let duplicate = try GameDialogueSpeech.selection(count: 3, preferred: [0, 1, 2],
                                                         names: ["Full Mix (Mic, Chat)", "Mic", "Chat"]) { _ in true }
        XCTAssertEqual(duplicate, [1, 2])
        let partial = try GameDialogueSpeech.selection(count: 3, preferred: [0, 1, 2],
                                                       names: ["Game + Mic + Chat", "Mic", "Chat"]) { _ in true }
        XCTAssertEqual(partial, [0, 1, 2])
    }

    func testAutomaticChecksEverySilentTrackOnlyOnce() throws {
        var inspected: [Int] = []
        let result = try GameDialogueSpeech.selection(count: 4, preferred: [1, 3]) { index in
            inspected.append(index)
            return false
        }
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(inspected, [1, 3, 0, 2])
        XCTAssertThrowsError(try GameDialogueSpeech.selection(count: 3, preferred: [0, 1],
                                                               names: ["Game + Mic", "Mic", "Game"]) {
            if $0 == 2 { throw CancellationError() }
            return true
        })
    }

    func testPacketBoundariesCannotCreateOrHideAWord() {
        var activity = GameDialogueSpeech.Activity(sampleRate: rate)
        // A single packet of quiet sound is not a complete 20 ms frame.
        XCTAssertFalse(activity.add([0.002]))
        XCTAssertFalse(activity.add([Float](repeating: 0, count: 319)))
        XCTAssertFalse(activity.audibleTail)
        XCTAssertFalse(activity.add([Float](repeating: 0, count: 155)))
        XCTAssertTrue(activity.add([Float](repeating: 0.002, count: 165)))
        var final = GameDialogueSpeech.Activity(sampleRate: rate)
        XCTAssertFalse(final.add([Float](repeating: 0.01, count: 150)))
        XCTAssertTrue(final.audibleTail)
    }
}
