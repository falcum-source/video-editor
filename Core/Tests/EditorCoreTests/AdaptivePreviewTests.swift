import XCTest
@testable import EditorCore

final class AdaptivePreviewTests: XCTestCase {
    /// Feeds one measurement a second from `start`, each made by `make(second)`; returns the levels after each.
    @discardableResult
    private func play(_ policy: inout AdaptivePreviewPolicy, from start: Double, seconds: Int,
                      _ make: (Int) -> PlaybackSample) -> [Int] {
        var levels: [Int] = []
        for i in 0..<seconds {
            policy.observe(make(i), at: start + Double(i + 1))
            levels.append(policy.level)
        }
        return levels
    }

    /// 60 fps, smooth: 4 ms a frame, nothing skipped. `drawn` grows as it would.
    private func smooth(_ i: Int, base: Int = 0) -> PlaybackSample {
        PlaybackSample(framesPerSecond: 60, targetFramesPerSecond: 60, averageRenderMilliseconds: 4,
                       slowestRenderMilliseconds: 6, droppedFrames: base, framesDrawn: (i + 1) * 60)
    }

    /// 60 fps wanted, 40 drawn, 20 skipped every second.
    private func dropping(_ i: Int, since: Int = 0) -> PlaybackSample {
        PlaybackSample(framesPerSecond: 40, targetFramesPerSecond: 60, averageRenderMilliseconds: 14,
                       slowestRenderMilliseconds: 30, droppedFrames: (i - since + 1) * 20, framesDrawn: (i + 1) * 40)
    }

    private func started(at t: Double = 0) -> AdaptivePreviewPolicy {
        var p = AdaptivePreviewPolicy()
        p.playbackStarted(at: t)
        return p
    }

    func testSmoothPlayingStaysAtFullSize() {
        var p = started()
        let levels = play(&p, from: 0, seconds: 60) { self.smooth($0) }
        XCTAssertEqual(Set(levels), [0])
        XCTAssertEqual(p.scale, 1)
        XCTAssertEqual(p.reason, .none)
        XCTAssertNil(p.changedAt)
    }

    func testFirstSecondAfterStartIsLeftOut() {
        var p = started()
        // The first measurement (decoders starting up) is bad; only it.
        p.observe(dropping(0), at: 1)
        XCTAssertEqual(p.level, 0)
        play(&p, from: 1, seconds: 5) { self.smooth($0 + 1, base: 20) }
        XCTAssertEqual(p.level, 0)
    }

    func testAboutASecondOfDroppedFramesLowersOneLevel() {
        var p = started()
        play(&p, from: 0, seconds: 3) { self.smooth($0) }
        p.observe(dropping(3, since: 3), at: 4)
        XCTAssertEqual(p.level, 1)
        XCTAssertEqual(p.reason, .droppedFrames)
        XCTAssertEqual(p.changedAt, 4)
        XCTAssertEqual(p.scale, 0.75)
    }

    func testSlowFramesWithoutDropsLowerToo() {
        var p = started()
        play(&p, from: 0, seconds: 2) { self.smooth($0) }
        // Every frame on time but each takes longer than 16.7 ms to draw: no room left at all.
        p.observe(PlaybackSample(framesPerSecond: 60, targetFramesPerSecond: 60, averageRenderMilliseconds: 21,
                                 droppedFrames: 0, framesDrawn: 180), at: 3)
        XCTAssertEqual(p.level, 1)
        XCTAssertEqual(p.reason, .slowFrames)
    }

    func testASingleSkipIsLetPass() {
        var p = started()
        play(&p, from: 0, seconds: 2) { self.smooth($0) }
        // One frame skipped (a cut), fps a hair under.
        p.observe(PlaybackSample(framesPerSecond: 59, targetFramesPerSecond: 60, averageRenderMilliseconds: 5,
                                 droppedFrames: 1, framesDrawn: 179), at: 3)
        XCTAssertEqual(p.level, 0)
    }

    func testTheMeasurementsJustAfterAChangeAreLeftOut() {
        var p = started()
        play(&p, from: 0, seconds: 1) { self.smooth($0) }
        p.observe(dropping(1, since: 1), at: 2)
        XCTAssertEqual(p.level, 1)
        // The next one still straddles the change: not counted.
        p.observe(dropping(2, since: 1), at: 3)
        XCTAssertEqual(p.level, 1)
        // Then still too much: one more level.
        p.observe(dropping(3, since: 1), at: 4)
        XCTAssertEqual(p.level, 2)
    }

    func testNeverBelowTheLastLevel() {
        var p = started()
        let levels = play(&p, from: 0, seconds: 30) { self.dropping($0) }
        XCTAssertEqual(levels.max(), p.maxLevel)
        XCTAssertEqual(p.level, 3)
        XCTAssertEqual(p.scale, 0.375)
    }

    func testRaisedAgainAfterACalmStretch() {
        var p = started()
        play(&p, from: 0, seconds: 1) { self.dropping($0) }
        p.observe(dropping(1), at: 2)
        XCTAssertEqual(p.level, 1)
        // Calm at the smaller size: 4 ms a frame. 8 s later (after the settle time) it goes back up.
        var levels: [Int] = []
        for i in 0..<12 {
            p.observe(smooth(i + 2, base: 40), at: Double(3 + i))
            levels.append(p.level)
        }
        XCTAssertEqual(levels.first, 1)
        XCTAssertEqual(levels.last, 0)
        XCTAssertEqual(p.reason, .recovered)
        // Not before about 8 s of calm.
        XCTAssertEqual(levels.firstIndex(of: 0), 8)
    }

    func testNoRaiseWithoutHeadroom() {
        var p = started()
        play(&p, from: 0, seconds: 2) { self.dropping($0) }
        XCTAssertEqual(p.level, 1)
        // On time at the smaller size but 12 ms a frame: the level above would not keep up.
        play(&p, from: 2, seconds: 60) {
            PlaybackSample(framesPerSecond: 60, targetFramesPerSecond: 60, averageRenderMilliseconds: 12,
                           droppedFrames: 40, framesDrawn: ($0 + 3) * 60)
        }
        XCTAssertEqual(p.level, 1)
    }

    /// A timeline just too heavy for the full size: each raise is taken back, and the waits grow, so it switches
    /// rarely and spends most of the time at the level that plays.
    func testNoFlappingOnABorderlineTimeline() {
        var p = started()
        var t = 0.0, dropped = 0, drawn = 0
        var levels: [Int] = []
        for _ in 0..<400 {
            t += 1
            if p.level == 0 {
                dropped += 20; drawn += 40
                p.observe(PlaybackSample(framesPerSecond: 40, targetFramesPerSecond: 60, averageRenderMilliseconds: 15,
                                         droppedFrames: dropped, framesDrawn: drawn), at: t)
            } else {
                drawn += 60
                p.observe(PlaybackSample(framesPerSecond: 60, targetFramesPerSecond: 60, averageRenderMilliseconds: 5,
                                         droppedFrames: dropped, framesDrawn: drawn), at: t)
            }
            levels.append(p.level)
        }
        func changes(_ l: ArraySlice<Int>) -> Int { zip(l, l.dropFirst()).filter { $0 != $1 }.count }
        // Waits of 8, 16, 32, 64, 64… seconds: a try about once a minute once settled, not one every few seconds.
        XCTAssertLessThanOrEqual(changes(levels[...]), 18)
        XCTAssertLessThanOrEqual(changes(levels[200...]), 7)
        XCTAssertGreaterThan(levels.filter { $0 == 1 }.count, 300)
        XCTAssertEqual(p.currentRaiseAfter, 64)
        XCTAssertEqual(levels.max(), 1)
    }

    func testTheWaitShrinksAgainAfterARaiseThatHeld() {
        var p = started()
        var t = 0.0, dropped = 0, drawn = 0
        func step(_ bad: Bool) {
            t += 1
            if bad { dropped += 20; drawn += 40 } else { drawn += 60 }
            p.observe(PlaybackSample(framesPerSecond: bad ? 40 : 60, targetFramesPerSecond: 60,
                                     averageRenderMilliseconds: bad ? 15 : 5, droppedFrames: dropped, framesDrawn: drawn),
                      at: t)
        }
        step(false); step(true)
        XCTAssertEqual(p.level, 1)
        while p.level == 1 { step(false) }      // raised after 8 s
        step(false); step(true)                 // taken back at once: the wait doubles
        XCTAssertEqual(p.level, 1)
        XCTAssertEqual(p.currentRaiseAfter, 16)
        while p.level == 1 { step(false) }
        for _ in 0..<30 { step(false) }         // this raise held
        step(true)
        XCTAssertEqual(p.level, 1)
        XCTAssertEqual(p.currentRaiseAfter, 8)
    }

    func testCountersStartingAgainAreNoDrops() {
        var p = started()
        play(&p, from: 0, seconds: 3) { PlaybackSample(framesPerSecond: 60, targetFramesPerSecond: 60,
                                                       averageRenderMilliseconds: 4, droppedFrames: 50,
                                                       framesDrawn: ($0 + 1) * 60) }
        // A new drawing (new timeline): drawn and dropped start from 0 again. Not a jump of -50.
        p.observe(PlaybackSample(framesPerSecond: 60, targetFramesPerSecond: 60, averageRenderMilliseconds: 4,
                                 droppedFrames: 0, framesDrawn: 60), at: 4)
        XCTAssertEqual(p.level, 0)
        // But skips counted in the new drawing's first second are.
        p.observe(PlaybackSample(framesPerSecond: 40, targetFramesPerSecond: 60, averageRenderMilliseconds: 4,
                                 droppedFrames: 20, framesDrawn: 40), at: 5)
        XCTAssertEqual(p.level, 1)
    }

    func testUnknownRateChangesNothing() {
        var p = started()
        play(&p, from: 0, seconds: 10) { _ in
            PlaybackSample(framesPerSecond: 10, targetFramesPerSecond: 0, averageRenderMilliseconds: 90,
                           droppedFrames: 0, framesDrawn: 0)
        }
        XCTAssertEqual(p.level, 0)
    }

    func testStoppingForgetsWhatWasCounted() {
        var p = started()
        play(&p, from: 0, seconds: 1) { self.dropping($0) }
        // Half the calm needed, then a pause: starting again starts the count again.
        p.observe(dropping(1), at: 2)
        XCTAssertEqual(p.level, 1)
        play(&p, from: 3, seconds: 5) { self.smooth($0 + 2, base: 40) }
        p.playbackStopped()
        p.playbackStarted(at: 100)
        play(&p, from: 100, seconds: 6) { self.smooth($0 + 8, base: 40) }
        XCTAssertEqual(p.level, 1)
        play(&p, from: 106, seconds: 4) { self.smooth($0 + 14, base: 40) }
        XCTAssertEqual(p.level, 0)
    }

    // MARK: Conditions

    func testHeatSetsALowestLevel() {
        var p = AdaptivePreviewPolicy()
        XCTAssertFalse(p.setConditions(heat: .fair, lowPower: false, at: 1))
        XCTAssertEqual(p.level, 0)
        XCTAssertFalse(p.pausesBackgroundWork)
        XCTAssertTrue(p.setConditions(heat: .serious, lowPower: false, at: 2))
        XCTAssertEqual(p.level, 1)
        XCTAssertEqual(p.reason, .heat)
        XCTAssertTrue(p.pausesBackgroundWork)
        XCTAssertTrue(p.setConditions(heat: .critical, lowPower: false, at: 3))
        XCTAssertEqual(p.level, 2)
        // Cooling down gives back what the playing itself allows (here: everything), without waiting.
        XCTAssertTrue(p.setConditions(heat: .nominal, lowPower: false, at: 4))
        XCTAssertEqual(p.level, 0)
        XCTAssertEqual(p.reason, .conditionsEased)
        XCTAssertFalse(p.pausesBackgroundWork)
    }

    func testCoolingDownKeepsWhatThePlayingNeeds() {
        var p = started()
        play(&p, from: 0, seconds: 2) { self.dropping($0) }
        XCTAssertEqual(p.level, 1)
        p.setConditions(heat: .critical, lowPower: false, at: 3)
        XCTAssertEqual(p.level, 2)
        p.setConditions(heat: .nominal, lowPower: false, at: 4)
        XCTAssertEqual(p.level, 1)
        XCTAssertEqual(p.performanceLevel, 1)
    }

    func testCalmUnderAFloorDoesNotRaiseThePlayingsLevel() {
        var p = started()
        p.setConditions(heat: .serious, lowPower: false, at: 0)
        // Smooth at the floor's level for a long time: that says nothing about the full size.
        play(&p, from: 0, seconds: 60) { self.smooth($0) }
        XCTAssertEqual(p.level, 1)
        XCTAssertEqual(p.performanceLevel, 0)
        // Struggling even at the floor's level lowers below it.
        play(&p, from: 60, seconds: 1) { self.dropping($0 + 60, since: 60) }
        XCTAssertEqual(p.level, 2)
        XCTAssertEqual(p.performanceLevel, 2)
    }

    func testLowPowerMode() {
        var p = AdaptivePreviewPolicy()
        XCTAssertTrue(p.setConditions(heat: .nominal, lowPower: true, at: 1))
        XCTAssertEqual(p.level, 1)
        XCTAssertEqual(p.reason, .lowPower)
        XCTAssertFalse(p.pausesBackgroundWork)
        XCTAssertFalse(p.setConditions(heat: .nominal, lowPower: true, at: 2))
        XCTAssertTrue(p.setConditions(heat: .nominal, lowPower: false, at: 3))
        XCTAssertEqual(p.level, 0)
    }

    func testMemoryWarningHoldsALevelDownForAWhile() {
        var p = AdaptivePreviewPolicy()
        XCTAssertTrue(p.memoryWarning(at: 10))
        XCTAssertEqual(p.level, 1)
        XCTAssertEqual(p.reason, .memory)
        XCTAssertFalse(p.tick(at: 30))
        XCTAssertEqual(p.level, 1)
        // A second warning holds it longer.
        XCTAssertFalse(p.memoryWarning(at: 30))
        XCTAssertFalse(p.tick(at: 45))
        XCTAssertTrue(p.tick(at: 60))
        XCTAssertEqual(p.level, 0)
        XCTAssertEqual(p.reason, .conditionsEased)
        XCTAssertNil(p.memoryHeldUntil)
    }

    func testFloorsTogether() {
        var p = AdaptivePreviewPolicy()
        p.setConditions(heat: .serious, lowPower: true, at: 0)
        p.memoryWarning(at: 0)
        XCTAssertEqual(p.level, 1)
        p.setConditions(heat: .nominal, lowPower: true, at: 1)
        XCTAssertEqual(p.level, 1)
        p.setConditions(heat: .nominal, lowPower: false, at: 2)
        XCTAssertEqual(p.level, 1)       // the memory hold is still on
        p.tick(at: 31)
        XCTAssertEqual(p.level, 0)
    }

    // MARK: Cache budget

    func testCacheBudgetScalesWithTheDevice() {
        let gb: UInt64 = 1 << 30
        let small = CacheBudget.forDevice(physicalMemory: 3 * gb)
        let ipad = CacheBudget.forDevice(physicalMemory: 8 * gb)
        let big = CacheBudget.forDevice(physicalMemory: 16 * gb)
        let huge = CacheBudget.forDevice(physicalMemory: 64 * gb)
        XCTAssertLessThan(small.total, ipad.total)
        XCTAssertLessThanOrEqual(ipad.total, big.total)
        XCTAssertEqual(big, huge)
        // About an eighth of the memory at most.
        for (budget, memory) in [(small, 3 * gb), (ipad, 8 * gb), (big, 16 * gb)] {
            XCTAssertLessThanOrEqual(UInt64(budget.total), memory / 7)
        }
        // Never below what makes the caches useful.
        let tiny = CacheBudget.forDevice(physicalMemory: 512 << 20)
        XCTAssertGreaterThanOrEqual(tiny.stills, 64 << 20)
        XCTAssertGreaterThanOrEqual(tiny.thumbnails, 24 << 20)
    }
}
