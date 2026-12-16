import EditorCore
import Foundation

// What each action of the catalogue does (the catalogue itself, with ids, titles, symbols and default shortcuts, is
// Core's ActionList.swift). Menus, keyboard shortcuts, gestures and the command palette all run actions through
// `model.perform(actionID:argument:)`; docs/effects-and-keyframes.md, "Actions and shortcuts".

/// One editing command: its description (`spec`) and how it runs on a model.
struct EditorAction: Identifiable {
    /// How it runs: at once, or as work in the background that ends in an edit (analysis, recording).
    enum Run {
        case now((EditorModel, ActionArgument?) -> Bool)
        case background(@MainActor (EditorModel, ActionArgument?) async -> Bool)
    }

    let spec: ActionSpec
    private let enabled: (EditorModel, ActionArgument?) -> Bool
    private let run: Run

    init(_ spec: ActionSpec, enabled: @escaping (EditorModel, ActionArgument?) -> Bool, run: Run) {
        self.spec = spec
        self.enabled = enabled
        self.run = run
    }

    var id: String { spec.id }
    var title: String { spec.title }
    var category: ActionCategory { spec.category }
    /// An SF Symbol name.
    var symbol: String { spec.symbol }
    var summary: String { spec.summary }
    var defaultShortcut: KeyShortcut? { spec.shortcut }
    var parameter: ActionParameter? { spec.parameter }
    var effect: ActionEffect { spec.effect }
    var runsInBackground: Bool { if case .background = run { return true }; return false }

    /// Whether it can run now, with this argument (or its parameter's default): for greying out menu items and
    /// palette rows. Cheap.
    func isEnabled(_ model: EditorModel, argument: ActionArgument? = nil) -> Bool {
        guard spec.accepts(argument) else { return false }
        return enabled(model, spec.resolve(argument))
    }

    /// Runs it. True when it did something (for background work: when the work started; its edit comes later).
    /// False, changing nothing, when it isn't possible now.
    @discardableResult
    func perform(_ model: EditorModel, argument: ActionArgument? = nil) -> Bool {
        guard isEnabled(model, argument: argument) else { return false }
        let value = spec.resolve(argument)
        switch run {
        case .now(let body):
            return body(model, value)
        case .background(let body):
            Task { @MainActor in _ = await body(model, value) }
            return true
        }
    }

    /// Runs it and waits for background work to end. True when it did what it says.
    @MainActor
    func performAndWait(_ model: EditorModel, argument: ActionArgument? = nil) async -> Bool {
        guard isEnabled(model, argument: argument) else { return false }
        let value = spec.resolve(argument)
        switch run {
        case .now(let body): return body(model, value)
        case .background(let body): return await body(model, value)
        }
    }

    /// Every action, in the catalogue's order.
    static let all: [EditorAction] = ActionSpec.all.compactMap(EditorAction.make)
    private static let byID: [String: EditorAction] = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

    static func named(_ id: String) -> EditorAction? { byID[id] }

    /// The machine-readable description of every action and its argument (JSON: `catalog.json()`).
    static var catalog: ActionCatalog { .standard }
}

/// Something only the screens can do (open the export sheet, zoom the timeline…), asked for by an action of effect
/// `.interface`. The interface listens with `model.interfaceRequests`.
struct EditorInterfaceRequest {
    let actionID: String
    let argument: ActionArgument?
}

extension Notification.Name {
    /// Posted with the model as object and the `EditorInterfaceRequest` under "request".
    static let editorInterfaceRequest = Notification.Name("EditorInterfaceRequest")
}

// MARK: - What each action does

extension EditorAction {
    private typealias Model = EditorModel
    private typealias Arg = ActionArgument?

    /// The behaviour for a catalogue entry; nil for an id this version of the app doesn't know (none: a test
    /// checks it).
    static func make(_ spec: ActionSpec) -> EditorAction? {
        func now(_ enabled: @escaping (Model, Arg) -> Bool, _ body: @escaping (Model, Arg) -> Bool) -> EditorAction {
            EditorAction(spec, enabled: enabled, run: .now(body))
        }
        func later(_ enabled: @escaping (Model, Arg) -> Bool,
                   _ body: @escaping @MainActor (Model, Arg) async -> Bool) -> EditorAction {
            EditorAction(spec, enabled: enabled, run: .background(body))
        }
        let always: (Model, Arg) -> Bool = { _, _ in true }
        let hasSelection: (Model, Arg) -> Bool = { m, _ in m.selectedClip != nil }
        let selectedPicture: (Model, Arg) -> Bool = { m, _ in m.selectedClip.map(m.isPicture) ?? false }
        let selectedTimed: (Model, Arg) -> Bool = { m, _ in m.selectedClip.map(m.hasSpeed) ?? false }
        let id = spec.id

        // Families: one action per preset, transition, ramp and fit.
        if let preset = id.dropPrefix("effects.preset.").flatMap({ EffectPreset.builtIn($0) }) {
            return now({ m, a in m.targetClip(a).map(m.isPicture) ?? false }) { m, a in
                guard let clip = m.targetClip(a) else { return false }
                return m.applyEffectPreset(preset, to: clip.id)
            }
        }
        if let mood = id.dropPrefix("audio.mood.").flatMap(SoundMood.init(rawValue:)) {
            return now({ m, a in m.targetClip(a).flatMap { m.soundClip(of: $0.id) } != nil }) { m, a in
                m.addSoundMood(mood, to: m.targetClip(a)?.id)
            }
        }
        if let ramp = id.dropPrefix("speed.ramp.").flatMap(SpeedRampPreset.init(rawValue:)) {
            return now(selectedTimed) { m, _ in m.applySpeedRampPreset(ramp) }
        }
        if let fit = id.dropPrefix("clip.fit.").flatMap(FitMode.init(rawValue:)) {
            return now(selectedPicture) { m, _ in m.changedProject { m.setFit(fit) } }
        }
        if let layout = id.dropPrefix("clip.layout.").flatMap(SplitLayout.init(rawValue:)) {
            return now({ m, _ in !m.layoutCandidates.isEmpty }) { m, _ in m.applySplitLayout(layout) }
        }
        if let corner = id.dropPrefix("clip.pip.").flatMap(LayoutCorner.init(rawValue:)) {
            return now({ m, _ in m.selectedClip.map { m.isPicture($0) && !m.isAdjustmentLayer($0.id) } ?? false }) { m, _ in
                m.applyPictureInPicture(corner: corner)
            }
        }
        if let kind = id.dropPrefix("transitions.").flatMap(TransitionKind.init(rawValue:)) {
            return now({ m, _ in m.selection.map(m.canHaveTransition) ?? false }) { m, a in
                guard let clip = m.selection else { return false }
                return m.setTransition(Transition(kind: kind, duration: m.frameTime(seconds: a?.number ?? 1)), for: clip)
            }
        }

        switch id {
        // File
        case "audio.autoCensor", "file.export", "file.exportFCPXML", "file.exportPremiereXML", "file.exportEDL":
            return now({ m, _ in m.project.duration > .zero }) { m, a in m.requestInterface(id, a) }
        case "file.import", "view.zoomIn", "view.zoomOut", "view.zoomToFit", "view.commandPalette", "view.shortcuts":
            return now(always) { m, a in m.requestInterface(id, a) }
        case "file.save":
            return now(always) { m, _ in m.saveNow() }

        // Media
        case "media.paste":
            // ⌘V: copied clips when the clipboard holds them, else media from another app. Reading another app's
            // media from a key press may make iOS ask, unless the press came through the system's paste
            // (`keyCommands` gives ⌘V the standard `paste(_:)`; EditorModel+Paste.swift). Clips never ask.
            return later({ m, _ in m.canPaste }) { m, _ in await m.paste() }
        case "media.replaceEverywhere":
            return now({ m, a in
                guard let media = a?.id, let clip = m.selectedClip else { return false }
                return media != clip.mediaID && m.project.mediaItem(media) != nil
            }) { m, a in
                guard let media = a?.id, let clip = m.selectedClip else { return false }
                return !(m.replaceMediaEverywhere(clip.mediaID, with: media)?.replaced.isEmpty ?? true)
            }

        // Edit
        case "edit.undo":
            return now({ m, _ in m.canUndo }) { m, _ in m.undo(); return true }
        case "edit.redo":
            return now({ m, _ in m.canRedo }) { m, _ in m.redo(); return true }
        case "edit.split":
            return now({ m, _ in m.clips(at: m.snappedPlayhead).contains { $0.start < m.snappedPlayhead } }) { m, _ in
                m.changedProject { m.splitAtPlayhead() }
            }
        case "edit.razor":
            return now({ m, _ in m.clips(at: m.snappedPlayhead).contains { $0.start < m.snappedPlayhead } }) { m, _ in
                let cut = m.snappedPlayhead
                return m.proEdit("Razor") { $0.splitAll(at: cut) }
            }
        case "edit.delete", "edit.rippleDelete":
            return now(hasSelection) { m, _ in m.changedProject { m.deleteSelection(ripple: id == "edit.rippleDelete") } }
        case "edit.lift":
            return now({ m, _ in m.hasMarks }) { m, _ in m.lift() }
        case "edit.extract":
            return now({ m, _ in m.hasMarks }) { m, _ in m.extract() }
        case "edit.insert", "edit.overwrite":
            return now({ m, a in a?.id.flatMap(m.project.mediaItem) != nil }) { m, a in
                guard let media = a?.id else { return false }
                return id == "edit.insert" ? m.insertSource(media) : m.overwriteSource(media)
            }
        case "edit.selectClipAtPlayhead":
            return now({ m, _ in m.topClip(at: m.snappedPlayhead) != nil }) { m, _ in
                m.selection = m.topClip(at: m.snappedPlayhead)?.id
                return true
            }
        case "edit.deselect":
            return now({ m, _ in m.selection != nil || !m.selectedClipIDs.isEmpty }) { m, _ in m.select(nil); return true }
        case "edit.selectAll":
            return now({ m, _ in !m.project.isEmpty }) { m, _ in m.selectAll(); return true }
        case "edit.copy":
            return now({ m, _ in m.hasSelection }) { m, _ in m.copySelection() }
        case "edit.cut":
            return now({ m, _ in m.hasSelection }) { m, _ in m.cutSelection() }
        case "edit.paste", "edit.pasteInsert":
            let insert = id == "edit.pasteInsert"
            return later({ m, _ in m.canPasteClips }) { m, _ in await m.pasteClips(insert: insert) }
        case "edit.pasteAttributes":
            return now({ m, _ in m.hasSelection && m.canPasteClips }) { m, a in
                // Without a list the screens ask which (a dialog ticked with `clipboardAttributes`).
                guard let list = a?.text else { return m.requestInterface(id, a) }
                guard let attributes = ClipAttributes(list: list) else { return false }
                return m.pasteAttributes(attributes)
            }
        case "edit.removeAttributes":
            return now({ m, _ in m.hasSelection }) { m, a in
                guard let list = a?.text else { return m.requestInterface(id, a) }
                guard let attributes = ClipAttributes(list: list) else { return false }
                return m.removeAttributes(attributes)
            }
        case "edit.duplicate":
            return now({ m, _ in m.hasSelection }) { m, _ in m.duplicateSelection() }
        case "edit.group":
            return now({ m, _ in m.canGroupSelection }) { m, _ in m.groupSelection() }
        case "edit.ungroup":
            return now({ m, _ in m.selectionIsGrouped }) { m, _ in m.ungroupSelection() }

        // Trim
        case "trim.rippleStartToPlayhead", "trim.rippleEndToPlayhead":
            let start = id == "trim.rippleStartToPlayhead"
            return now({ m, _ in m.trimTarget() != nil }) { m, _ in
                guard let clip = m.trimTarget() else { return false }
                let cut = m.snappedPlayhead
                guard start else { return m.rippleTrimEnd(clip.id, to: cut) }
                let done = m.rippleTrimStart(clip.id, to: cut)
                // As in Premiere: the playhead goes to where the trimmed clip now starts.
                if done { m.player.seek(to: clip.start) }
                return done
            }
        case "trim.rollLeft", "trim.rollRight":
            let sign: Int64 = id == "trim.rollLeft" ? -1 : 1
            return now({ m, _ in m.selectedClip.map(m.hasNextClip) ?? false }) { m, a in
                guard let clip = m.selectedClip else { return false }
                return m.rollEdit(clip.id, to: clip.end + m.frameTime(sign * Int64(a?.integer ?? 1)))
            }
        case "trim.slipLeft", "trim.slipRight":
            let sign: Int64 = id == "trim.slipLeft" ? -1 : 1
            return now(selectedTimed) { m, a in
                guard let clip = m.selection else { return false }
                return m.slip(clip, by: m.frameTime(sign * Int64(a?.integer ?? 1)))
            }
        case "trim.slideLeft", "trim.slideRight":
            let sign: Int64 = id == "trim.slideLeft" ? -1 : 1
            return now(hasSelection) { m, a in
                guard let clip = m.selection else { return false }
                return m.slide(clip, by: m.frameTime(sign * Int64(a?.integer ?? 1)))
            }

        // Marks
        case "marks.in":
            return now(always) { m, _ in m.changedProject { m.markIn() } }
        case "marks.out":
            return now(always) { m, _ in m.changedProject { m.markOut() } }
        case "marks.clip":
            return now(hasSelection) { m, _ in m.changedProject { m.markSelectedClip() } }
        case "marks.clearIn":
            return now({ m, _ in m.inPoint != nil }) { m, _ in m.changedProject { m.setInPoint(nil) } }
        case "marks.clearOut":
            return now({ m, _ in m.outPoint != nil }) { m, _ in m.changedProject { m.setOutPoint(nil) } }
        case "marks.clear":
            return now({ m, _ in m.hasMarks }) { m, _ in m.changedProject { m.clearInOut() } }
        case "marks.goToIn":
            return now({ m, _ in m.inPoint != nil }) { m, _ in m.goToInPoint(); return true }
        case "marks.goToOut":
            return now({ m, _ in m.outPoint != nil }) { m, _ in m.goToOutPoint(); return true }

        // Playback
        case "playback.playPause":
            return now({ m, _ in m.project.duration > .zero }) { m, _ in m.player.togglePlay(); return true }
        case "playback.shuttleBackward":
            return now({ m, _ in m.project.duration > .zero }) { m, _ in m.shuttle(.backward); return true }
        case "playback.stop":
            return now(always) { m, _ in m.shuttle(.stop); return true }
        case "playback.shuttleForward":
            return now({ m, _ in m.project.duration > .zero }) { m, _ in m.shuttle(.forward); return true }
        case "playback.stepBackward", "playback.stepForward", "playback.stepBackward5", "playback.stepForward5":
            let sign = id.hasPrefix("playback.stepBackward") ? -1 : 1
            let fixed = id.hasSuffix("5") ? 5 : nil
            return now(always) { m, a in
                m.stepFrame(sign * (fixed ?? a?.integer ?? 1))
                return true
            }
        case "playback.previousEdit", "playback.nextEdit":
            let direction: EditDirection = id == "playback.nextEdit" ? .next : .previous
            return now({ m, _ in m.project.editPoint(direction, from: m.player.time) != nil }) { m, _ in
                m.jumpToEdit(direction)
                return true
            }
        case "playback.goToStart":
            return now(always) { m, _ in m.player.seek(to: .zero); return true }
        case "playback.goToEnd":
            return now(always) { m, _ in m.player.seek(to: m.project.duration); return true }
        case "playback.goToTime":
            return now(always) { m, a in
                guard let time = a?.time else { return false }
                m.player.seek(to: m.project.settings.frameRate.snap(time))
                return true
            }

        // Markers
        case "markers.add":
            return now(always) { m, a in m.addMarker(name: a?.text ?? "") != nil }
        case "markers.next", "markers.previous":
            let forward = id == "markers.next"
            return now({ m, _ in
                forward ? m.project.marker(after: m.player.time) != nil : m.project.marker(before: m.player.time) != nil
            }) { m, _ in m.goToMarker(forward: forward) }
        case "markers.addSceneMarkers":
            return later({ m, a in m.targetClip(a).map { m.isMedia($0, .video) && !$0.freeze } ?? false }) { m, a in
                guard let clip = m.targetClip(a) else { return false }
                return await m.detectScenes(in: clip.id, split: false, markers: true)
            }
        case "markers.addHighlightMarkers":
            return later({ m, a in
                m.targetClip(a).map { !$0.freeze && m.highlightMedia(.id($0.mediaID)) != nil } ?? false
                    && !m.highlightProgress.isRunning
            }) { m, a in
                guard let clip = m.targetClip(a) else { return false }
                return await m.markHighlights(inClip: clip.id)
            }
        case "markers.remove":
            return now({ m, a in m.markerTarget(a) != nil }) { m, a in
                guard let marker = m.markerTarget(a) else { return false }
                return m.changedProject { m.removeMarker(marker.id) }
            }

        case "media.highlightSubclips":
            return later({ m, a in m.highlightMedia(a) != nil && !m.highlightProgress.isRunning }) { m, a in
                guard let media = m.highlightMedia(a) else { return false }
                return await m.makeHighlightSubclips(ofMedia: media)
            }
        case "sequence.assembleHighlights":
            return later({ m, a in m.highlightMedia(a) != nil && !m.highlightProgress.isRunning }) { m, a in
                guard let media = m.highlightMedia(a) else { return false }
                return await m.assembleHighlights(ofMedia: media) != nil
            }

        // Clip
        case "clip.unlink":
            return now({ m, _ in m.selectionIsLinked }) { m, _ in m.changedProject { m.unlinkSelection() } }
        case "clip.freezeFrame":
            return now({ m, _ in m.clips(at: m.snappedPlayhead).contains(where: m.isPicture) }) { m, a in
                m.freezeFrame(duration: m.frameTime(seconds: a?.number ?? 2))
            }
        case "clip.stabilize":
            return later({ m, a in m.targetClip(a).map { m.isMedia($0, .video) } ?? false }) { m, a in
                guard let clip = m.targetClip(a) else { return false }
                return await m.stabilize(clip.id)
            }
        case "clip.removeStabilization":
            return now({ m, a in m.targetClip(a)?.stabilization != nil }) { m, a in
                guard let clip = m.targetClip(a) else { return false }
                return m.changedProject { m.removeStabilization(clip.id) }
            }
        case "clip.blurFaces":
            return later({ m, a in m.targetClip(a).map { m.isMedia($0, .video) } ?? false }) { m, a in
                guard let clip = m.targetClip(a) else { return false }
                return await m.blurFaces(clipID: clip.id)
            }
        case "clip.autoReframe":
            return later({ m, a in
                guard !m.isDragging, let clip = m.targetClip(a) else { return false }
                return m.reframeTarget(clip.id) != nil
            }) { m, a in
                guard let clip = m.targetClip(a) else { return false }
                return await m.autoReframe(clipID: clip.id)
            }
        case "clip.sceneEditDetection":
            return later({ m, a in m.targetClip(a).map { m.isMedia($0, .video) && !$0.freeze } ?? false }) { m, a in
                guard let clip = m.targetClip(a) else { return false }
                return await m.detectScenes(in: clip.id)
            }
        case "clip.replaceWithMedia":
            return now({ m, a in
                guard let media = a?.id, let clip = m.selectedClip else { return false }
                return m.canReplaceClip(clip.id, with: media)
            }) { m, a in
                guard let media = a?.id else { return false }
                return m.replaceClip(with: media)
            }
        case "clip.resetLayout":
            return now({ m, _ in m.selectedClip.map { m.isPicture($0) && !m.isAdjustmentLayer($0.id) } ?? false }) { m, _ in
                m.changedProject { _ = m.resetLayout() }
            }
        case "clip.resetColor":
            return now({ m, _ in m.selectedClip.map { $0.color != .identity } ?? false }) { m, _ in
                m.changedProject { m.adjustSelection("Reset colour") { $0.color = .identity } }
            }

        // Speed
        case "speed.set", "speed.normal", "speed.half", "speed.double":
            let fixed: Double? = ["speed.normal": 1, "speed.half": 0.5, "speed.double": 2][id]
            return now(selectedTimed) { m, a in
                guard let speed = fixed ?? a?.number else { return false }
                return m.changedProject { m.setSpeed(speed) }
            }
        case "speed.reverse":
            return now(selectedTimed) { m, a in
                guard let clip = m.selectedClip else { return false }
                return m.setReversed(a?.flag ?? !clip.reversed)
            }
        case "speed.clearRamp":
            return now({ m, _ in m.selectedClip?.speedRamp != nil }) { m, _ in m.clearSpeedRamp() }

        // Transitions
        case "transitions.default":
            return now({ m, _ in m.selection.map(m.canHaveTransition) ?? false }) { m, _ in
                guard let clip = m.selection else { return false }
                return m.setTransition(Transition(kind: .crossDissolve, duration: m.frameTime(seconds: 1)), for: clip)
            }
        case "transitions.remove":
            return now({ m, _ in m.selectedClip?.transitionIn != nil }) { m, _ in
                guard let clip = m.selection else { return false }
                return m.setTransition(nil, for: clip)
            }

        // Titles and captions
        case "text.addTitle":
            return now(always) { m, a in
                var content = TitleContent()
                if let words = a?.text, !words.isEmpty { content.text = words }
                return m.addTitle(content)
            }
        case "text.captions":
            return later({ m, _ in m.project.duration > .zero && !m.captionProgress.isRunning }) { m, _ in
                await m.generateCaptions()
            }
        case "text.captionsFromTranscript":
            return later({ m, _ in
                // Avoid projecting every repeated word merely to show a command.
                !m.captionProgress.isRunning && !m.transcripts.all.isEmpty &&
                    m.project.transcribedClips().contains { m.transcript(of: $0.clip.mediaID)?.words.isEmpty == false }
            }) { m, _ in
                await m.generateTranscriptCaptions(style: CaptionStyle().withSpeakerColors(count: 64))
            }
        case "text.captionMode":
            return now({ m, _ in m.targetCaptionTrack != nil }) { m, a in
                guard let track = m.targetCaptionTrack,
                      let mode = CaptionMode(rawValue: a?.text ?? CaptionMode.shortPhrases.rawValue) else { return false }
                let style = CaptionStyle().withMode(mode)
                let preview = CaptionTimingPreview(.init(project: m.project, trackID: track, style: style))
                if let issue = preview.issue {
                    m.message = issue
                    return false
                }
                guard preview.estimated == 0 else {
                    m.message = "Review estimated word timings in Auto captions before regrouping."
                    return false
                }
                return m.resegmentCaptions(trackID: track, style: style)
            }
        case "text.bleepMarkers":
            return now({ m, _ in !m.project.captionTracks.isEmpty }) { m, _ in m.addBleepMarkers() > 0 }

        // Colour
        case "color.auto":
            return later(selectedPicture) { m, _ in await m.autoColor() }
        case "color.resetGrade":
            return now({ m, _ in m.selectedClip.map { $0.color.grade != .identity } ?? false }) { m, _ in
                m.changedProject { m.resetGrade() }
            }

        // Audio
        case "audio.enhanceVoice":
            return now({ m, _ in m.selection.flatMap { m.soundClip(of: $0) } != nil }) { m, a in
                guard let id = m.selection else { return false }
                return m.enhanceVoice(clipID: id, strength: a?.number ?? VoiceEnhancer.defaultStrength)
            }
        case "audio.makeVoiceLevel":
            return later({ m, _ in
                !m.loudnessProgress.isMeasuring && !m.project.voiceClips(for: m.selectedIDs).isEmpty
            }) { m, a in await m.makeVoiceLevel(target: a?.number ?? VoiceLevel.defaultTarget) }
        case "audio.normalizeClip":
            return later({ m, _ in m.selection.flatMap { m.soundClip(of: $0) } != nil }) { m, a in
                guard let clip = m.selection else { return false }
                return await m.normalizeLoudness(target: .forLUFS(a?.number), scope: .clip(clip))
            }
        case "audio.normalizeMix":
            return later({ m, _ in m.project.duration > .zero }) { m, a in
                await m.normalizeLoudness(target: .forLUFS(a?.number), scope: .mix)
            }
        case "audio.detectBeats":
            return later({ m, a in
                guard let clip = m.targetClip(a), let sound = m.soundClip(of: clip.id) else { return false }
                return !m.audioAnalysis.isRunning && m.project.mediaItem(sound.mediaID)?.hasAudio == true
            }) { m, a in await m.detectBeats(clipID: m.targetClip(a)?.id) }
        case "audio.snapToBeats":
            return now(always) { m, a in
                m.snapToBeats = a?.flag ?? !m.snapToBeats
                return true
            }
        case "audio.beatMarkers":
            return now({ m, _ in m.beatSourceClip != nil }) { m, a in m.addBeatMarkers(every: a?.integer ?? 1) }
        case "audio.cutToBeats":
            return now({ m, _ in m.beatSourceClip != nil && !m.defaultBeatTargets().isEmpty }) { m, a in
                m.cutToBeats(every: a?.integer ?? 1)
            }
        case "audio.splitAtBeats":
            return now({ m, _ in m.beatSourceClip != nil && m.selectedClip != nil }) { m, a in
                m.splitAtBeats(every: a?.integer ?? 1)
            }
        case "audio.remix":
            return later({ m, _ in m.remixClip != nil && !m.audioAnalysis.isRunning }) { m, a in
                await m.remixMusic(to: MusicRemixEnd(rawValue: a?.text ?? "") ?? .videoEnd) != nil
            }
        case "audio.syncBySound":
            return later({ m, a in
                guard let clip = m.selectedClip, !m.audioAnalysis.isRunning, m.soundClip(of: clip.id) != nil else { return false }
                return (a?.id ?? m.defaultSyncReference(for: clip.id)?.id) != nil
            }) { m, a in await m.syncBySound(reference: a?.id) }
        case "audio.removeSilences":
            return later({ m, _ in m.project.duration > .zero && !m.audioAnalysis.isRunning }) { m, a in
                var settings = SilenceSettings()
                if let threshold = a?.number { settings.threshold = threshold }
                return await m.removeSilences(settings: settings)
            }
        case "audio.voiceOver":
            return later(always) { m, _ in
                if m.isRecordingVoiceOver {
                    m.stopVoiceOver()
                    return true
                }
                return await m.startVoiceOver()
            }

        // Tracks
        case "tracks.addVideo", "tracks.addAudio":
            let kind: TrackKind = id == "tracks.addVideo" ? .video : .audio
            return now(always) { m, _ in m.changedProject { m.addTrack(kind) } }

        // Sequence
        case "sequence.nest":
            return now(hasSelection) { m, _ in m.nestSelection() }
        case "sequence.unnest":
            return now({ m, _ in m.selection.map(m.isCompoundClip) ?? false }) { m, _ in m.unnest() }
        case "sequence.open":
            return now({ m, a in m.targetClip(a).map { m.isCompoundClip($0.id) } ?? false }) { m, a in
                guard let clip = m.targetClip(a) else { return false }
                return m.openSequence(clip.id)
            }
        case "sequence.close":
            return now({ m, _ in !m.timelinePath.isEmpty }) { m, _ in m.closeSequence() }
        case "sequence.adjustmentLayer":
            return now(always) { m, _ in m.addAdjustmentLayer() }

        // Transcript
        case "transcript.transcribe":
            return later({ m, _ in !m.untranscribedMedia.isEmpty }) { m, _ in await m.transcribeTimeline() }
        case "transcript.removeFillers":
            return later({ m, _ in !m.timelineTranscript.isEmpty }) { m, _ in
                await m.removeFillers(settings: FillerSettings())
            }

        default:
            return nil
        }
    }
}

// MARK: - Helpers for the actions

extension EditorModel {
    /// The playhead on the project's frames.
    var snappedPlayhead: Time { project.settings.frameRate.snap(player.time) }

    /// Whole frames of the project as a time (negative: back).
    func frameTime(_ count: Int64) -> Time { Time(flicks: count * project.settings.frameRate.frame.flicks) }

    /// Seconds rounded to the project's frames, at least one frame.
    func frameTime(seconds: Double) -> Time {
        let rate = project.settings.frameRate
        guard seconds.isFinite else { return rate.frame }
        return max(rate.frame, rate.snap(Time(seconds: seconds)))
    }

    var hasMarks: Bool { inPoint != nil || outPoint != nil }

    /// Every clip under a time, top video track first, then the audio tracks.
    func clips(at time: Time) -> [Clip] {
        let order = project.videoTracks.reversed() + project.audioTracks
        return order.compactMap { track in track.clips.first { $0.range.contains(time) } }
    }

    /// The topmost clip under a time.
    func topClip(at time: Time) -> Clip? { clips(at: time).first }

    /// The clip a clip action works on: the one named by the argument, else the selected one.
    func targetClip(_ argument: ActionArgument?) -> Clip? {
        if let id = argument?.id { return project.clip(id) }
        return selectedClip
    }

    /// For Q and W: the selected clip when the playhead is inside it, else the topmost clip the playhead is inside
    /// (not at its first frame, where there is nothing to trim).
    func trimTarget() -> Clip? {
        let time = snappedPlayhead
        if let clip = selectedClip, clip.start < time, time < clip.end { return clip }
        return clips(at: time).first { $0.start < time }
    }

    /// The marker the argument names, else the one at the playhead (within a frame).
    func markerTarget(_ argument: ActionArgument?) -> Marker? {
        if let id = argument?.id { return project.markers.first { $0.id == id } }
        let frame = project.settings.frameRate.frame
        let now = player.time
        return project.markers.first { abs($0.time.flicks - now.flicks) < frame.flicks }
    }

    func isMedia(_ clip: Clip, _ kind: MediaKind) -> Bool { project.mediaItem(clip.mediaID)?.kind == kind }

    /// On a video track: it has a picture (effects, fit and colour apply).
    func isPicture(_ clip: Clip) -> Bool {
        project.tracks.contains { $0.kind == .video && $0.clips.contains { $0.id == clip.id } }
    }

    /// Plays media with a length of its own (video or sound), so speed, slip and reverse apply.
    func hasSpeed(_ clip: Clip) -> Bool { isMedia(clip, .video) || isMedia(clip, .audio) }

    /// Another clip starts where this one ends, on its track (a roll needs it).
    func hasNextClip(_ clip: Clip) -> Bool {
        project.tracks.contains { track in
            track.clips.contains { $0.id == clip.id } && track.clips.contains { $0.start == clip.end && $0.id != clip.id }
        }
    }

    /// Runs a model call that returns nothing and says whether it changed the project.
    func changedProject(_ body: () -> Void) -> Bool {
        let before = rootProject
        body()
        return rootProject != before
    }

    /// Asks the screens to do something (`interfaceRequests`).
    func requestInterface(_ actionID: String, _ argument: ActionArgument?) -> Bool {
        let request = EditorInterfaceRequest(actionID: actionID, argument: argument)
        NotificationCenter.default.post(name: .editorInterfaceRequest, object: self, userInfo: ["request": request])
        return true
    }
}

extension LoudnessTarget {
    /// The named target for its loudness, else a custom one; −14 (streaming) when nil.
    static func forLUFS(_ lufs: Double?) -> LoudnessTarget {
        guard let lufs else { return .streaming }
        return presets.first { $0.lufs == lufs } ?? .custom(lufs)
    }
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
