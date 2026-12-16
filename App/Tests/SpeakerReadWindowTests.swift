import EditorCore
import XCTest
@testable import Editor

final class SpeakerReadWindowTests: XCTestCase {
    private func word(_ start: Double, _ duration: Double = 0.3) -> TranscriptWord {
        TranscriptWord(text: "word", start: Time(seconds: start), duration: Time(seconds: duration))
    }

    func testReadsOnlyTheSelectedSpeech() {
        let words = [word(0), word(0.5), word(1), word(10), word(25)]
        let plan = SpeakerReadWindow.plan(words: words, indices: [1, 2, 3], length: Time(seconds: 30))
        XCTAssertEqual(plan.map(\.indices), [[1, 2], [3]])
        XCTAssertEqual(plan.map(\.range), [TimeRange(start: words[1].start, end: words[2].end), words[3].range])
    }

    func testSkipsIneligibleWordsBeforeOpeningTheReader() {
        var words = [word(0), word(1), word(2, 0.1), word(3), word(3.2), word(5), word(6)]
        words[0].speakerCleared = true
        words[1].confidence = 0.3
        words[5].confidence = 0
        let plan = SpeakerReadWindow.plan(words: words, indices: Array(words.indices), length: Time(seconds: 6))
        XCTAssertEqual(plan.map(\.indices), [[5]])
    }

    func testNestedRepliesCannotBorrowAnEarlierCorrectionEvenAfterATrim() throws {
        var words = [word(0), word(1, 1), word(1.02, 0.18), word(1.25, 0.21),
                     word(1.5, 0.21), word(1.75, 0.21), word(2), word(2.5)]
        words[0].speaker = 7
        words[1].speaker = 9
        let file = Transcript(mediaID: UUID(), locale: "en", words: words)
        let saved = try XCTUnwrap(Transcript.decode(file.encoded()))
        for selection in [Array(words.indices), [0, 3, 4, 5, 6, 7]] {
            let plan = SpeakerReadWindow.plan(words: saved.words, indices: selection, length: Time(seconds: 3))
            let eligible = plan.flatMap(\.indices)
            XCTAssertEqual(eligible, [0, 6, 7])
            // The clear word beginning exactly at the end still counts.
            let voice = SpeakerReading(pitch: 3, brightness: -10, level: -20)
            let labels = SpeakerReading.labels(eligible.map { (voice, saved.words[$0].speaker) }, reserved: [9])
            XCTAssertEqual(labels, [7, 7, 7])
        }
    }

    func testOverlapFilterMatchesAllSourceWordsAcrossSelectionGaps() {
        let words = (0..<240).map { i in
            word(Double(i) * 0.2, i.isMultiple(of: 17) ? 1.25 : 0.18)
        }
        let indices = words.indices.filter { !$0.isMultiple(of: 3) }
        let expected = indices.filter { i in
            !words.indices.contains { j in
                i != j && words[i].end > words[j].start && words[i].start < words[j].end
            }
        }
        let plan = SpeakerReadWindow.plan(words: words, indices: indices, length: Time(seconds: 50))
        XCTAssertEqual(plan.flatMap(\.indices), expected)
    }

    func testLimitsLongContinuousSpeechAndKeepsTheLastWord() {
        let words = (0..<50).map { word(Double($0) * 0.25, 0.25) }
        let plan = SpeakerReadWindow.plan(words: words, indices: Array(words.indices), length: Time(seconds: 12.5))
        XCTAssertEqual(plan.map(\.range.duration), [Time(seconds: 12), Time(seconds: 0.5)])
        XCTAssertEqual(plan.flatMap(\.indices), Array(words.indices))
    }

    func testDecodedSilenceAndUndecodedGapsAreDifferentEvidence() {
        var pcm = [Float](repeating: 0, count: 12)
        var decoded = IndexSet()
        for offset in [-1, 3, 8, 14] {
            decoded.insert(integersIn: SpeakerReadWindow.place([0, 0, 0, 0], at: offset, into: &pcm))
        }
        XCTAssertTrue(decoded.contains(integersIn: 0..<7))
        XCTAssertTrue(decoded.contains(integersIn: 8..<12))
        XCTAssertFalse(decoded.contains(integersIn: 6..<9))
        XCTAssertEqual(pcm, Array(repeating: 0, count: 12))
        decoded.insert(integersIn: SpeakerReadWindow.place([0], at: 7, into: &pcm))
        XCTAssertTrue(decoded.contains(integersIn: 0..<12))
    }

    func testSingleOutputSampleLossAndExtraAllocatedSlot() throws {
        let length = Time(seconds: 1.1)
        var pcm = [Float](repeating: -1, count: 52_801)
        let n = try XCTUnwrap(SpeakerReadWindow.exactFrames(duration: length, capacity: pcm.count))
        XCTAssertEqual(n, 52_800)
        XCTAssertNil(SpeakerReadWindow.exactFrames(duration: length, capacity: n - 1))
        XCTAssertNil(SpeakerReadWindow.exactFrames(duration: length + Time(flicks: 1), capacity: n + 1))
        var decoded = IndexSet(integersIn: 0..<(n - 1))
        SpeakerReadWindow.recoverTail(Array(repeating: 0.25, count: 4_000), rate: 16_000,
                                      into: &pcm, decoded: &decoded, frames: n)
        XCTAssertEqual(decoded, IndexSet(integersIn: 0..<n))
        XCTAssertEqual(Array(pcm.suffix(3)), [-1, 0.25, -1])
    }

    func testPacketRoundingNeverBridgesAWholeMissingSample() {
        for hz in [16_000, 44_100, 48_000] {
            let tick = Time.perSecond / Int64(hz)
            let expected = Time(flicks: 1_024 * tick)
            for jitter in [-1, 0, 1] {
                let offset = expected + Time(flicks: Int64(jitter))
                XCTAssertTrue(SpeakerReadWindow.packetStarts(at: offset, frame: 1_024, rate: hz))
            }
            for shift in [-tick, -tick / 2, tick / 2, tick] {
                let offset = expected + Time(flicks: shift)
                XCTAssertFalse(SpeakerReadWindow.packetStarts(at: offset, frame: 1_024, rate: hz))
            }
        }
    }

    func testConversionTailNeedsRealCoverageAtBothMicRates() {
        for rate in [16_000, 44_100] {
            var native = [Float](repeating: 0, count: rate / 4)
            native[native.count - 1] = 0.25
            var pcm = [Float](repeating: 0, count: 192_000)
            var decoded = IndexSet(integersIn: 0..<191_936)
            decoded.remove(140)
            let initial = decoded
            for missing in [Array(native.dropLast()), native + [0], [Float.nan] + Array(native.dropFirst())] {
                SpeakerReadWindow.recoverTail(Array(missing), rate: rate, into: &pcm, decoded: &decoded)
                XCTAssertEqual(decoded, initial)
            }
            SpeakerReadWindow.recoverTail(native, rate: rate, into: &pcm, decoded: &decoded)
            XCTAssertEqual(pcm.last, 0.25)
            XCTAssertTrue(decoded.contains(integersIn: 168_000..<192_000))
            XCTAssertFalse(decoded.contains(140))
            XCTAssertNil(SpeakerReadWindow.missingTail(frames: pcm.count, decoded: decoded))
        }
        XCTAssertNil(SpeakerReadWindow.missingTail(frames: 24_000, decoded: IndexSet()))
        XCTAssertNil(SpeakerReadWindow.missingTail(frames: 24_000, decoded: IndexSet(integersIn: 0..<6000)))
    }

    func testLateBuffersAndPrerollStayAtTheirSourceTimes() {
        var pcm = [Float](repeating: 0, count: 8)
        SpeakerReadWindow.place([1, 2, 3], at: -1, into: &pcm)
        SpeakerReadWindow.place([4, 5], at: 4, into: &pcm)
        SpeakerReadWindow.place([6, 7], at: 7, into: &pcm)
        SpeakerReadWindow.place([8], at: 9, into: &pcm)
        XCTAssertEqual(pcm, [2, 3, 0, 0, 4, 5, 0, 6])
    }
}
