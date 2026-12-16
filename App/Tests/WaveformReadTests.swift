import EditorCore
import XCTest
@testable import Editor

final class WaveformReadTests: XCTestCase {
    func testRecyclingBeforeNextPacketKeepsOneReadAndOnlyTheCurrentReceiver() throws {
        var reads = WaveformReads<Int>()
        var viewers = WaveformViewers()
        var results: [Int] = []
        let job = try XCTUnwrap(reads.start(0, for: .timeline(viewers)) { _ in results.append(-1) })
        for i in 0..<1_000 {
            XCTAssertTrue(viewers.join())
            viewers.detach()
            XCTAssertFalse(job.stopIfUnused())
            viewers.detach()
            XCTAssertFalse(viewers.join())
            viewers = WaveformViewers()
            XCTAssertNil(reads.start(0, for: .timeline(viewers)) { _ in results.append(i) })
        }
        XCTAssertFalse(job.stopIfUnused())
        let finished = reads.finish(0, job: job)
        XCTAssertTrue(finished.current)
        finished.callbacks.forEach { $0(nil) }
        XCTAssertEqual(results, [999])
    }

    func testCancelledMicRetiresTheIncompleteMixButNotItsReplacement() throws {
        var reads = WaveformReads<Int>()
        var collected = 0
        let first = WaveformViewers()
        let mix = try XCTUnwrap(reads.start(-1, for: .timeline(first)) { _ in })
        let mic = try XCTUnwrap(reads.start(0, for: .mix(mix)) { _ in collected += 1 })
        let game = try XCTUnwrap(reads.start(1, for: .mix(mix)) { _ in collected += 1 })
        first.detach()
        XCTAssertTrue(mic.stopIfUnused())

        let replacement = try XCTUnwrap(reads.start(-1, for: .timeline(WaveformViewers())) { _ in })
        let newMic = try XCTUnwrap(reads.start(0, for: .mix(replacement)) { _ in collected += 1 })
        XCTAssertNil(reads.start(1, for: .mix(replacement)) { _ in collected += 1 })
        XCTAssertFalse(game.stopIfUnused())
        let old = reads.finish(0, job: mic)
        XCTAssertFalse(old.current)
        old.callbacks.forEach { $0(nil) }
        for (stream, job) in [(0, newMic), (1, game)] {
            let done = reads.finish(stream, job: job)
            XCTAssertTrue(done.current)
            done.callbacks.forEach { $0(nil) }
        }
        XCTAssertEqual(collected, 4, "Both mixes must leave their dispatch groups")
        XCTAssertFalse(reads.finish(-1, job: mix).current)
        XCTAssertTrue(reads.finish(-1, job: replacement).current)
    }

    func testQueuedPansSkipUnwatchedFilesButKeepSharedAndAnalysisInputs() throws {
        var reads = WaveformReads<Int>()
        var queued: [WaveformReads<Int>.Job] = []
        for i in 0..<1_000 {
            let viewers = WaveformViewers()
            queued.append(try XCTUnwrap(reads.start(i, for: .timeline(viewers)) { _ in }))
            if i != 999 { viewers.detach() }
        }
        let mix = try XCTUnwrap(reads.start(-1, for: .analysis) { _ in })
        XCTAssertNil(reads.start(1, for: .mix(mix)) { _ in })
        XCTAssertNil(reads.start(42, for: .analysis) { _ in })
        XCTAssertEqual(queued.indices.filter { !queued[$0].stopIfUnused() }, [1, 42, 999])
        for i in queued.indices {
            let result = reads.finish(i, job: queued[i])
            XCTAssertEqual(result.current, [1, 42, 999].contains(i))
        }
    }
}
