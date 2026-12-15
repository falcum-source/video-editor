import EditorCore
import Foundation

// Replace with clip and layout presets (picture in picture, split screens, facecams). Each is one undo step and
// returns false, with `message` saying why, when nothing changed. Core: ReplaceClip.swift, Layouts.swift.
// docs/effects-and-keyframes.md, "Replace with clip" and "Layouts".
extension EditorModel {
    // MARK: Replace with clip

    /// Whether a media item can take a clip's place (kinds and track; it may still be too short).
    func canReplaceClip(_ clipID: UUID, with mediaID: UUID) -> Bool {
        project.canReplace(clipID, with: mediaID)
    }

    /// Puts a media item in a clip's place (the selected clip when nil), keeping its effects, transform, keyframes,
    /// colour, speed and length; its linked sound follows unless `linkedSound` is false. `alignment`: from the new
    /// media's source in mark (default), the same media time, or matching a frame (`replaceClipMatchingFrame`).
    /// One undo step ("Replace with clip"); the replaced clip stays selected.
    @discardableResult
    func replaceClip(_ clipID: UUID? = nil, with mediaID: UUID, alignment: ReplaceAlignment = .sourceIn,
                     linkedSound: Bool = true) -> Bool {
        guard let id = clipID ?? selection else { return false }
        var failure: Error?
        let done = edit("Replace with clip") { p in
            do {
                try p.replaceClipMedia(id, with: mediaID, alignment: alignment, linkedSound: linkedSound)
            } catch {
                failure = error
                throw error
            }
        }
        if !done { message = replaceMessage(failure, mediaID: mediaID) }
        return done
    }

    /// Replace with clip so the frame at `sourceTime` of the new media (the source viewer's playhead) shows at the
    /// timeline's playhead (Premiere's "Match Frame"). The playhead must be over the clip; else its nearer end
    /// counts.
    @discardableResult
    func replaceClipMatchingFrame(_ clipID: UUID? = nil, with mediaID: UUID, sourceTime: Time,
                                  linkedSound: Bool = true) -> Bool {
        replaceClip(clipID, with: mediaID, alignment: .match(sourceTime: sourceTime, timelineTime: snappedPlayhead),
                    linkedSound: linkedSound)
    }

    /// Puts a media item in place of every use of another, in every timeline (nested sequences included), at the
    /// same media times; linked sound follows. One undo step ("Replace media"). nil, with `message`, when nothing
    /// could be replaced; otherwise what was done (`skipped`: clips on locked tracks or longer than the new media,
    /// also said in `message`).
    @discardableResult
    func replaceMediaEverywhere(_ oldMediaID: UUID, with newMediaID: UUID) -> ReplaceReport? {
        var report: ReplaceReport?
        var failure: Error?
        let done = editRoot("Replace media") { p in
            do {
                report = try p.replaceMediaEverywhere(oldMediaID, with: newMediaID)
            } catch {
                failure = error
                throw error
            }
        }
        guard done, let report else {
            message = replaceMessage(failure, mediaID: newMediaID)
            return nil
        }
        if report.replaced.isEmpty {
            message = report.skipped.isEmpty ? "That media isn't used on the timeline." : "No clip could be replaced."
            return report.skipped.isEmpty ? report : nil
        }
        if !report.skipped.isEmpty {
            let n = report.skipped.count
            message = "\(n) clip\(n == 1 ? " was" : "s were") left as \(n == 1 ? "it was" : "they were"): on a locked track or longer than the new media."
        }
        return report
    }

    private func replaceMessage(_ error: Error?, mediaID: UUID) -> String {
        let name = project.mediaItem(mediaID)?.name ?? "That media"
        switch error as? EditError {
        case .noRoom?: return "\(name) is too short for the clip."
        case .trackLocked?: return "The clip is on a locked track."
        case .wrongTrackKind?: return "\(name) can't go in that clip's place."
        default: return error is NestError ? "A sequence can't go inside itself." : "Couldn't replace the clip."
        }
    }

    // MARK: Layouts

    /// The clips a split screen arranges now: those under the playhead on visible video tracks, top track first.
    var layoutCandidates: [UUID] { project.layoutCandidates(at: snappedPlayhead) }

    /// The cells of a split screen in this project's frame (frame shares from the top-left corner), for drawing a
    /// layout picker or a preview.
    func layoutCells(_ layout: SplitLayout, options: LayoutOptions = .splitScreen) -> [LayoutCell] {
        layout.cells(frameWidth: project.settings.width, frameHeight: project.settings.height, options: options)
    }

    /// Arranges clips in a split screen, the first clip in the first cell (`clipIDs` nil: `layoutCandidates`).
    /// One undo step ("Split screen").
    @discardableResult
    func applySplitLayout(_ layout: SplitLayout, clipIDs: [UUID]? = nil, options: LayoutOptions = .splitScreen) -> Bool {
        let ids = clipIDs ?? layoutCandidates
        guard !ids.isEmpty else {
            message = "Put clips on tracks above each other under the playhead first."
            return false
        }
        return layoutEdit("Split screen") { try $0.applySplitLayout(layout, to: ids, options: options) }
    }

    /// Shrinks a clip (the selected one when nil) into a corner, `size` of the frame's width. One undo step
    /// ("Picture in picture").
    @discardableResult
    func applyPictureInPicture(_ clipID: UUID? = nil, corner: LayoutCorner, size: Double = 0.33,
                               options: LayoutOptions = .pictureInPicture) -> Bool {
        guard let id = clipID ?? selection else { return false }
        return layoutEdit("Picture in picture") { try $0.applyPictureInPicture(id, corner: corner, size: size, options: options) }
    }

    /// A webcam clip (the selected one when nil) as a facecam: cropped to `face` (whole when nil; see
    /// `suggestFaceBox`), in a corner, cut to a shape. One undo step ("Facecam").
    @discardableResult
    func applyFacecam(_ clipID: UUID? = nil, face: PictureBox? = nil, corner: LayoutCorner = .bottomLeft,
                      size: Double = 0.28, shape: LayoutShape = .rounded, options: LayoutOptions = .pictureInPicture) -> Bool {
        guard let id = clipID ?? selection else { return false }
        return layoutEdit("Facecam") {
            try $0.applyFacecam(id, face: face, corner: corner, size: size, shape: shape, options: options)
        }
    }

    /// A game recording with the facecam in it (the selected clip when nil) as a vertical video: the face across
    /// the top `faceShare`, the game below, from a silent copy on a track above. Gives the copy's id. One undo
    /// step ("Facecam split").
    @discardableResult
    func applyFacecamSplit(_ clipID: UUID? = nil, face: PictureBox, game: PictureBox? = nil, faceShare: Double = 0.4,
                           options: LayoutOptions = .splitScreen) -> UUID? {
        guard let id = clipID ?? selection else { return nil }
        var copy: UUID?
        guard layoutEdit("Facecam split", { copy = try $0.applyFacecamSplit(id, face: face, game: game, faceShare: faceShare,
                                                                           options: options) }) else { return nil }
        return copy
    }

    /// Back to the whole frame (the selected clip when nil): no layout position, scale or crop. One undo step
    /// ("Reset layout").
    @discardableResult
    func resetLayout(_ clipID: UUID? = nil) -> Bool {
        guard let id = clipID ?? selection else { return false }
        return layoutEdit("Reset layout") { try $0.resetLayout(id) }
    }

    /// Where the largest face is in a clip's picture around the playhead (or `time`), grown to take in the head
    /// and shoulders, for `applyFacecam` and `applyFacecamSplit`. Reads a second of the clip in the background
    /// with the analysis bar. nil, with `message` (none when cancelled), when no face was found.
    @MainActor
    func suggestFaceBox(in clipID: UUID, at time: Time? = nil) async -> PictureBox? {
        guard let clip = project.clip(clipID), let item = project.mediaItem(clip.mediaID), item.kind == .video else {
            message = "Finding a face works on video clips."
            return nil
        }
        let at = project.settings.frameRate.snap(time ?? player.time).clamped(clip.start, clip.end)
        let from = clip.sourceTime(at: at)
        let range = TimeRange(start: max(.zero, min(from, item.duration - Time(seconds: 1))),
                              end: min(item.duration, max(from, .zero) + Time(seconds: 1)))
        guard let frames = await analyse(.faces, clipID: clipID, work: { reader, report in
            try VisionAnalysis.detectFaces(reader, range: range, perSecond: 4, progress: report)
        }) else { return nil }
        guard let face = frames.flatMap(\.boxes).max(by: { $0.width * $0.height < $1.width * $1.height }) else {
            message = "No face was found there."
            return nil
        }
        var box = face.grown(by: 2)
        box.width = min(box.width, 1); box.height = min(box.height, 1)
        box.centerX = min(max(box.centerX, -0.5 + box.width / 2), 0.5 - box.width / 2)
        box.centerY = min(max(box.centerY, -0.5 + box.height / 2), 0.5 - box.height / 2)
        return box
    }

    private func layoutEdit(_ name: String, _ change: (inout Project) throws -> Void) -> Bool {
        var failure: Error?
        let done = edit(name) { p in
            do { try change(&p) } catch {
                failure = error
                throw error
            }
        }
        if !done {
            switch failure as? EditError {
            case .trackLocked?: message = "The clip is on a locked track."
            case .wrongTrackKind?: message = "Layouts work on clips with a picture."
            default: message = "Couldn't lay out the clips."
            }
        }
        return done
    }
}
