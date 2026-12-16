import AVFoundation
import CoreImage
import EditorCore
import Foundation

// Pro colour for the screens: creative looks (LUTs), the Lumetri-style grade, scopes, Auto and Match to. Every
// change to the selected clip is one undo step; wrap slider drags in `beginDrag()` / `endDrag(name)`.
// Use editorSetColorValue for basic and grade sliders so animated values follow the playhead.
extension EditorModel {
    // MARK: Looks

    /// One reference per built-in look (intensity 1), for the look picker.
    var builtInLooks: [LUTReference] { BuiltInLook.allCases.map { LUTReference.builtIn($0) } }

    /// Where this project's imported `.cube` files are.
    var lutFolder: URL { LUTLibrary.folder(inProject: store.folder(project.id)) }

    /// The `.cube` files imported into this project (`.reference` to apply one). Reads the folder: call it when
    /// the picker opens, not in every redraw.
    var importedLUTs: [LUTLibrary.Imported] {
        let folder = lutFolder
        LUTLibrary.shared.register(folder)
        return LUTLibrary.shared.list(in: folder)
    }

    /// Brings a `.cube` file (from the Files picker) into the project and gives its reference, to pass to `setLUT`.
    /// Throws a readable error (`localizedDescription`) when the file isn't a usable `.cube`.
    @MainActor
    @discardableResult
    func importLUT(url: URL) async throws -> LUTReference {
        let folder = lutFolder
        let item = try await Task.detached(priority: .userInitiated) {
            try LUTLibrary.shared.importFile(at: url, into: folder)
        }.value
        objectWillChange.send()
        return item.reference
    }

    /// Removes an imported look from the project. Refused (false, with a message) while a clip uses it.
    @discardableResult
    func deleteImportedLUT(_ id: UUID) -> Bool {
        let users = project.clipsUsingLUT(id.uuidString)
        guard users.isEmpty else {
            message = users.count == 1 ? "A clip still uses this look." : "\(users.count) clips still use this look."
            return false
        }
        do {
            try LUTLibrary.shared.remove(id, from: lutFolder)
        } catch {
            message = "Couldn't remove the look."
            return false
        }
        objectWillChange.send()
        return true
    }

    /// Gives the selected clip a look (nil takes it away), at an intensity 0…1 (nil: the reference's own).
    @discardableResult
    func setLUT(_ lut: LUTReference?, intensity: Double? = nil) -> Bool {
        guard let id = selection else { return false }
        var lut = lut
        if let intensity { lut?.intensity = intensity }
        return edit(lut == nil ? "Remove look" : "Look") { try $0.setLUT(lut, of: id) }
    }

    /// The selected clip's look intensity, at the playhead when it is keyframed (sets that keyframe).
    @discardableResult
    func setLUTIntensity(_ value: Double) -> Bool {
        guard let id = selection else { return false }
        let time = player.time
        return edit("Look intensity") { try $0.setLUTIntensity(value, of: id, at: time) }
    }

    /// Turns keyframing of the look's intensity on (a keyframe at the playhead) or off.
    @discardableResult
    func setLUTIntensityKeyframing(_ on: Bool) -> Bool {
        guard let id = selection else { return false }
        let time = player.time
        return edit(on ? "Animate look" : "Stop animating look") { try $0.setLUTIntensityKeyframing(on, of: id, at: time) }
    }

    /// Removes the look intensity keyframe at the playhead.
    func removeLUTIntensityKeyframe() {
        guard let id = selection else { return }
        let time = player.time
        edit("Remove keyframe") { try $0.removeLUTIntensityKeyframe(of: id, at: time) }
    }

    /// How the selected clip's look intensity goes on from its keyframe at the playhead, keeping its value.
    @discardableResult
    func setLUTIntensityKeyframeEasing(_ easing: Easing) -> Bool {
        guard let id = selection else { return false }
        let time = player.time
        return edit("Keyframe easing") { try $0.setLUTIntensityKeyframeEasing(easing, of: id, at: time) }
    }

    // MARK: Grade

    /// Changes the selected clip's grade (curves, wheels, secondary); values are kept in range.
    @discardableResult
    func adjustGrade(_ name: String = "Grade", _ change: (inout ColorGrade) -> Void) -> Bool {
        guard let id = selection, let clip = project.clip(id) else { return false }
        var grade = clip.color.grade
        change(&grade)
        return edit(name) { try $0.setGrade(grade, of: id) }
    }

    /// Puts the selected clip's grade back to nothing (the basic correction and look stay).
    func resetGrade() {
        adjustSelection("Reset grade") { $0.color.clearGrade() }
    }

    func resetGradeSection(_ section: GradeSection) {
        adjustSelection("Reset " + section.rawValue) { $0.color.clearGrade(section) }
    }

    // MARK: Auto and Match

    /// Basic correction reads the clip before grading. Keep the timeline time from
    /// the tap so every animated control is keyed on the frame we measured.
    @MainActor
    @discardableResult
    func autoTone() async -> Bool {
        await autoTone { clip, project, time in
            guard let frame = await ColorFrames.pixels(of: clip, in: project, library: self.library,
                                                      at: time, color: .identity), !Task.isCancelled else { return nil }
            return await Task.detached(priority: .userInitiated) { AutoToneSample.suggest(frame) }.value
        }
    }

    @MainActor
    @discardableResult
    func autoTone(measure: (Clip, Project, Time) async -> AutoTone?) async -> Bool {
        let snapshot = project, path = timelinePath
        guard !Task.isCancelled, !isGone, !isDragging, let id = selection,
              let index = snapshot.locate(id), let clip = snapshot.clip(id) else { return false }
        guard !snapshot.tracks[index.track].locked else {
            message = "Unlock the track before using Auto tone."
            return false
        }
        guard let item = snapshot.mediaItem(clip.mediaID), item.kind == .video || item.kind == .image else {
            message = "There is no picture to measure here."
            return false
        }
        let time = EditorModel.analysisTime(clip, playhead: player.time)
        let suggestion = await measure(clip, snapshot, time)
        guard !Task.isCancelled, !isGone, !isDragging, selection == id, timelinePath == path else { return false }
        let current = project
        guard current.clip(id) == clip, current.mediaItem(clip.mediaID) == item,
              current.settings.frameRate == snapshot.settings.frameRate else { return false }
        guard let suggestion else {
            message = "There is no picture to measure here."
            return false
        }
        return edit("Auto tone") { try $0.applyAutoTone(suggestion, to: id, at: time) }
    }

    /// "Auto colour": measures the selected clip's own picture (before its colour) at the playhead (its middle if the
    /// playhead isn't on it) and sets exposure and the gain and lift wheels' balance. False when there is no
    /// picture to measure.
    @MainActor
    @discardableResult
    func autoColor() async -> Bool {
        guard let id = selection, let clip = project.clip(id) else { return false }
        let time = EditorModel.analysisTime(clip, playhead: player.time)
        guard let pixels = await ColorFrames.pixels(of: clip, in: project, library: library, at: time, color: .identity) else {
            message = "There is no picture to measure here."
            return false
        }
        let result = await Task.detached { ColorAnalysis.auto(pixels) }.value
        guard selection == id, project.clip(id) == clip, !isGone, !isDragging, !Task.isCancelled else { return false }
        return edit("Auto colour") { project in
            try project.applyAutoColor(result, to: id)
            // Use the frame measured at the start of the request, even if the
            // playhead moved while analysing. Static exposure is handled above.
            if clip.color.keyframes[.exposure]?.isEmpty == false {
                try project.setColorValue(.exposure, result.exposure, of: id, at: time)
            }
        }
    }

    /// "Match to": makes the selected clip's colour (after its basic correction) like another clip's frame as it
    /// shows (with its own colour), each at the playhead if it is on the clip, else the clip's middle.
    @MainActor
    @discardableResult
    func matchColor(to referenceClipID: UUID, strength: Double = 1) async -> Bool {
        guard let id = selection, id != referenceClipID, let clip = project.clip(id),
              let reference = project.clip(referenceClipID) else { return false }
        var basic = clip.color
        basic.lut = nil
        basic.clearGrade()
        let playhead = player.time
        guard let source = await ColorFrames.pixels(of: clip, in: project, library: library,
                                                    at: EditorModel.analysisTime(clip, playhead: playhead), color: basic),
              let target = await ColorFrames.pixels(of: reference, in: project, library: library,
                                                    at: EditorModel.analysisTime(reference, playhead: playhead),
                                                    color: reference.color) else {
            message = "There is no picture to match here."
            return false
        }
        var match = await Task.detached { ColorAnalysis.match(source: source, reference: target, strength: strength) }.value
        guard selection == id, project.clip(id) == clip, project.clip(referenceClipID) == reference,
              !isGone, !isDragging, !Task.isCancelled else { return false }
        match.matchesLightness = clip.color.grade.match?.matchesLightness ?? true
        return edit("Match colour") { try $0.setColorMatch(match, of: id) }
    }

    /// Takes the selected clip's colour match away.
    func removeColorMatch() {
        guard let id = selection else { return }
        edit("Remove colour match") { try $0.setColorMatch(nil, of: id) }
    }

    /// The match's strength, 0…1.
    func setColorMatchStrength(_ strength: Double) {
        adjustGrade("Match strength") { $0.match?.strength = strength }
    }

    private static func analysisTime(_ clip: Clip, playhead: Time) -> Time {
        clip.range.contains(playhead) ? playhead : clip.start + clip.duration.scaled(by: 0.5)
    }

    // MARK: Scopes

    /// Shows scopes of the frame on screen in `scopes`, updated at most 10 times a second while playing (and
    /// for every frame drawn when paused). An empty set stops them (call it when the panel closes): nothing is
    /// measured then.
    func showScopes(_ kinds: Set<ScopeKind>) {
        scopeMonitor.tap.onScopes = { [weak self] images in
            guard let self, !self.scopeMonitor.kinds.isEmpty else { return }
            self.scopes = images
        }
        scopeMonitor.show(kinds, compositor: { [weak self] in
            self?.player.player.currentItem?.customVideoCompositor as? Compositor
        }, redraw: { [weak self] in
            self?.measureStillFrame()
        })
        if kinds.isEmpty { scopes = nil }
    }

    /// Paused, the player draws no new frame for a scope panel that just opened: the frame on screen is drawn
    /// once more on its own, as the player would, and measured.
    private func measureStillFrame() {
        guard !player.isPlaying, let item = player.player.currentItem, let composition = item.videoComposition else { return }
        let kinds = scopeMonitor.kinds
        guard !kinds.isEmpty else { return }
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = Time(composition.frameDuration)
        let time = max(.zero, min(player.time, player.duration - (frame > .zero ? frame : .zero)))
        Task { @MainActor [weak self] in
            guard let picture = try? await generator.image(at: time.cm).image else { return }
            let images = await Task.detached { () -> ScopeImages? in
                ScopeTap.shrink(CIImage(cgImage: picture), context: ColorFrames.context,
                                colorSpace: ColorGradeRenderer.gradeSpace).map { ScopeTap.scopes(of: $0, kinds: kinds) }
            }.value
            guard let self, let images, self.scopeMonitor.kinds == kinds else { return }
            self.scopes = images
        }
    }
}
