import EditorCore
import XCTest
@testable import Editor

final class SharedEffectsTests: XCTestCase {
    private func fixture(overlap: Bool = false) throws -> (Project, UUID, UUID, UUID) {
        var project = Project(name: "Selected")
        let item = MediaItem(name: "Recording", kind: .video, fileName: "recording.mov", duration: Time(seconds: 6),
                             frameRate: .fps30, hasAudio: true)
        project.media = [item]
        let track = project.videoTracks[0].id
        let a = try project.insert(media: item.id, inTrack: track, at: .zero)
        let bTrack = project.addTrack(.video)
        let b = try project.insert(media: item.id, inTrack: bTrack, at: overlap ? .zero : a.end)
        let c = try project.insert(media: item.id, inTrack: track, at: Time(seconds: 15))
        try project.addEffect(.gaussianBlur, to: a.id)
        try project.addEffect(.sharpen, to: a.id)
        try project.addEffect(.gaussianBlur, to: a.id)
        try project.addEffect(.vignette, to: b.id)
        try project.addEffect(.gaussianBlur, to: b.id)
        let second = try project.addEffect(.gaussianBlur, to: b.id)
        try project.setEffectParameter("radius", of: second.id, in: b.id, to: 40, at: nil)
        try project.setEffectEnabled(second.id, in: b.id, false)
        return (project, a.id, b.id, c.id)
    }

    private func group(_ p: Project, _ a: UUID, _ b: UUID) throws -> EffectSelection {
        try XCTUnwrap(EffectSelection(project: p, path: [], primary: a, chosen: [a, b]))
    }

    func testGroupAndAudioSelectionMatchTheVisibleTimelineClosure() throws {
        var (p, a, b, c) = try fixture()
        let sound = try XCTUnwrap(p.linkedClips(of: a).first(where: { $0.id != a }))
        let ids = [a, b, c, sound.id]
        for grouped in [false, true] {
            if grouped { try p.group([a, b]) }
            for bits in 1..<16 {
                let chosen = ids.indices.compactMap { bits & (1 << $0) == 0 ? nil : ids[$0] }
                let pictures = Set(p.selectionClosure(chosen)).intersection([a, b, c])
                let selection = EffectSelection(project: p, path: [], primary: chosen.first, chosen: Set(chosen))
                if pictures.count < 2 { XCTAssertNil(selection) }
                else {
                    XCTAssertEqual(Set(try XCTUnwrap(selection).clips.map(\.id)), pictures)
                    if let primary = chosen.first, pictures.contains(primary) {
                        XCTAssertEqual(selection?.clips.first?.id, primary)
                    }
                }
            }
        }
    }

    func testMatchingByOccurrenceUsesOneUndoForContinuousDrag() throws {
        let (p, a, b, c) = try fixture()
        let selected = try group(p, a, b)
        XCTAssertEqual(selected.clips.map(\.id), [a, b])
        XCTAssertEqual(selected.shared.map(\.index), [0, 2])
        XCTAssertFalse(selected.shared[0].mixed("radius", at: .zero))
        let row = selected.shared[1]
        XCTAssertTrue(row.mixed("radius", at: .zero))
        XCTAssertTrue(row.mixedEnabled)
        var history = History(p)
        history.beginDrag()
        for value in 11...32 {
            try history.perform("Adjust effects") { try row.apply(.value("radius", Double(value), .zero), to: &$0, dragging: true) }
        }
        history.endDrag("Adjust effects")
        let changed = try group(history.project, a, b)
        XCTAssertFalse(changed.shared[1].mixed("radius", at: .zero))
        for clip in changed.clips {
            XCTAssertEqual(clip.effects.last?.value("radius", at: .zero), 32)
            XCTAssertEqual(clip.effects.dropLast(), p.clip(clip.id)?.effects.dropLast())
        }
        XCTAssertEqual(history.project.clip(c), p.clip(c))
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, p)
        XCTAssertFalse(history.undo())
    }

    func testKeyframesFollowEachSourceAndPlainValuesStayPlain() throws {
        var (p, a, b, _) = try fixture(overlap: true)
        let id = try XCTUnwrap(p.clip(b)?.effects.last?.id)
        let location = try XCTUnwrap(p.locate(b))
        p.tracks[location.track].clips[location.clip].reversed = true
        try p.setKeyframing(true, parameter: "radius", of: id, in: b, at: Time(seconds: 1))
        let prior = try XCTUnwrap(p.clip(b)?.effects.last?.parameters["radius"]?.keyframes.first)
        let row = try group(p, a, b).shared[1]
        let time = Time(seconds: 2)
        try row.apply(.value("radius", 36, time), to: &p)
        XCTAssertTrue(p.clip(a)?.effects.last?.parameters["radius"]?.keyframes.isEmpty == true)
        let changed = try XCTUnwrap(p.clip(b))
        let keys = try XCTUnwrap(changed.effects.last?.parameters["radius"]?.keyframes)
        XCTAssertEqual(keys.count, 2)
        XCTAssertTrue(keys.contains(prior))
        XCTAssertEqual(keys.first(where: { $0.time == changed.sourceTime(at: time) })?.value, 36)
        XCTAssertFalse(try group(p, a, b).shared[1].mixed("radius", at: time))
    }

    func testOutsideAnimatedMemberBlocksTheWholeEdit() throws {
        var (p, a, b, _) = try fixture()
        let id = try XCTUnwrap(p.clip(b)?.effects.last?.id)
        try p.setKeyframing(true, parameter: "radius", of: id, in: b, at: Time(seconds: 8))
        let row = try group(p, a, b).shared[1]
        XCTAssertFalse(row.editable("radius", at: .zero))
        let original = p
        XCTAssertThrowsError(try row.apply(.value("radius", 7, .zero), to: &p))
        XCTAssertEqual(p, original)
        XCTAssertTrue(row.editable("radius", at: Time(seconds: 8)))
    }

    func testStaleRemovalHiddenOrLockedTrackAndChangedMembershipAreRejected() throws {
        let (p, a, b, c) = try fixture()
        let selected = try group(p, a, b)
        let snapshot = EffectDragSnapshot(project: p, path: [], selection: a, chosen: [a, b])
        XCTAssertFalse(snapshot.matches(p, path: [], selection: a, chosen: [a, c]))
        let target = EffectTarget(projectID: p.id, path: [], clip: selected.clips[0], group: selected)
        XCTAssertTrue(target.accepts(p, path: [], selection: a))
        for lock in [false, true] {
            var changed = p
            let index = try XCTUnwrap(changed.locate(b)).track
            if lock { changed.tracks[index].locked = true } else { changed.tracks[index].hidden = true }
            let group = try group(changed, a, b)
            XCTAssertTrue(group.blocked)
            XCTAssertFalse(target.accepts(changed, path: [], selection: a))
            XCTAssertThrowsError(try EffectSelection.destinations(in: changed, target: a, selection: group))
            XCTAssertThrowsError(try selected.shared[1].apply(.remove, to: &changed))
            XCTAssertEqual(changed.clip(a), p.clip(a))
        }
        var changed = p
        try selected.shared[1].apply(.enable(true), to: &changed)
        XCTAssertFalse(try group(changed, a, b).shared[1].mixedEnabled)
        XCTAssertThrowsError(try selected.shared[1].apply(.remove, to: &changed))
        XCTAssertThrowsError(try selected.shared[1].apply(.value("radius", 15, .zero), to: &changed, dragging: true))
        let current = try group(changed, a, b)
        try current.shared[1].apply(.remove, to: &changed)
        XCTAssertEqual(try group(changed, a, b).shared.count, 1)
    }

    func testDropOnSelectedOrOtherClipPreservesLinkedSoundAndUndoesTogether() throws {
        let (p, a, b, c) = try fixture()
        let selected = try group(p, a, b)
        XCTAssertNil(EffectSelection(project: p, path: [], primary: a, chosen: [a]))
        for target in [a, b, c] {
            var history = History(p)
            try history.perform("Add effect") { project in
                for id in try EffectSelection.destinations(in: project, target: target, selection: selected) {
                    try project.addEffect(.crop, to: id)
                }
            }
            for id in [a, b, c] {
                XCTAssertEqual(history.project.clip(id)?.effects.last?.kind == .crop, (target == c) == (id == c))
            }
            XCTAssertEqual(history.project.audioTracks, p.audioTracks)
            XCTAssertTrue(history.undo())
            XCTAssertEqual(history.project, p)
            XCTAssertFalse(history.undo())
        }
    }
}
