import EditorCore
import Foundation

/// A manual choice binds one voice to a subject in one shot. The temporary
/// project has no prior X/Y keys on the candidates. Only successfully tracked
/// positions can be copied back, after approval to replace existing keys.
struct DialogueSubjectPlan: Sendable {
    let original: Project
    let path: [UUID]
    let shot: Clip
    let time: Time
    let name: String
    let plan: DialogueTracking.Plan
    let count: Int
    let replacing: Int
    private let prepared: Project

    enum Failure: LocalizedError {
        case shot, cues, excessive, busy, stale, protected, lost, same

        var errorDescription: String? {
            switch self {
            case .shot: "Move the playhead to a single visible video clip away from transitions."
            case .cues: "Choose a shot containing a full Game dialogue caption by this speaker."
            case .excessive: "There are too many captions in this shot. Split the video and try a shorter shot."
            case .busy: "Finish the current edit or analysis first."
            case .stale: "The sequence or recording changed. Choose the subject again."
            case .protected: "Confirm replacement of the existing position keys first."
            case .lost: "Couldn’t follow the subject above a caption. Try a clearer frame or a tighter box."
            case .same: "These captions already follow this path."
            }
        }
    }

    init(project: Project, path: [UUID], trackID: UUID, speaker: Int, at time: Time) throws {
        try Task.checkCancellation()
        guard let t = project.tracks.firstIndex(where: { $0.id == trackID }),
              project.tracks[t].isCaptions, !project.tracks[t].hidden,
              !project.tracks[t].locked, speaker >= 0 else { throw Failure.stale }
        let frame = project.settings.frameRate.floor(time)
        let layers = RenderPlan.videoSegments(project).first {
            $0.range.start <= frame && frame < $0.range.end
        }?.layers.filter { $0.clip.title == nil } ?? []
        guard layers.count == 1, let layer = layers.first, layer.transition == nil,
              layer.nested == nil, !layer.isAdjustment, layer.clip.opacity(at: frame) > 0.05,
              DialogueTracking.canMap(layer.clip), let item = project.mediaItem(layer.clip.mediaID),
              item.kind == .video else { throw Failure.shot }
        let target = layer.clip
        var copy = project
        var selected = Set<UUID>()
        var keyed = Set<UUID>()
        for (index, cue) in project.tracks[t].clips.enumerated() {
            guard cue.start >= target.start, cue.end <= target.end, cue.isEnabled, !cue.isRemapped,
                  cue.graphic == nil, cue.keyframes.motionPath == nil,
                  let title = cue.title, GameDialogue.matches(title),
                  Set(title.words.compactMap(\.speaker)) == [speaker] else { continue }
            selected.insert(cue.id)
            if !cue.keyframes.x.isEmpty || !cue.keyframes.y.isEmpty {
                keyed.insert(cue.id)
                copy.tracks[t].clips[index].keyframes.x = []
                copy.tracks[t].clips[index].keyframes.y = []
            }
        }
        guard !selected.isEmpty else { throw Failure.cues }
        var plan = try DialogueTracking.plan(copy, trackID: trackID, selected: selected)
        guard !plan.limited else { throw Failure.excessive }
        // A transition or second picture could enter later in the same clip.
        // Leave the entire affected caption alone, including its position keys.
        let blocked = Set(plan.probes.compactMap { $0.target?.id == target.id ? nil : $0.caption })
        plan.probes.removeAll { blocked.contains($0.caption) }
        let actual = Set(plan.probes.map { project.tracks[t].clips[$0.caption].id })
        guard !actual.isEmpty else { throw Failure.cues }
        self.original = project
        self.path = path
        self.shot = target
        self.time = frame
        self.name = item.name
        self.plan = plan
        self.count = actual.count
        self.replacing = actual.intersection(keyed).count
        self.prepared = copy
    }

    func isCurrent(_ project: Project, path: [UUID]) -> Bool {
        self.path == path && original == project
    }

    func apply(_ observations: [PictureBox?], replacing: Bool) throws -> (project: Project, count: Int) {
        guard replacing || self.replacing == 0 else { throw Failure.protected }
        guard observations.count == plan.probes.count else { throw Failure.stale }
        let result = try DialogueTracking.apply(plan, to: prepared, observations: observations, carryAfterLoss: false) {
            GameDialogue.estimatedWidth(of: $0, in: prepared.settings)
        }
        guard result.followed > 0 else { throw Failure.lost }
        var next = original
        let t = plan.track
        for i in Set(plan.probes.map(\.caption)) {
            let keys = result.project.tracks[t].clips[i].keyframes
            guard !keys.x.isEmpty, !keys.y.isEmpty else { continue }
            next.tracks[t].clips[i].keyframes.x = keys.x
            next.tracks[t].clips[i].keyframes.y = keys.y
        }
        guard next != original else { throw Failure.same }
        return (next, result.followed)
    }
}
