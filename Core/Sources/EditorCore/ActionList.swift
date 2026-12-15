import Foundation

// The editor's actions in menu order, with Premiere-like default shortcuts. Ids are stable: never rename one (saved
// shortcuts and an assistant use them); a changed meaning gets a new id. Families (effect presets, transitions,
// speed ramps, fits) follow the lists they come from, so a new preset is a new action by itself.
extension ActionSpec {
    public static let all: [ActionSpec] = {
        var list: [ActionSpec] = []
        list += file + media + edit + trim + marks + playback + markers + clip + speed
        list += effects + transitions + text + color + audio + tracks + sequence + transcript + view
        return list
    }()

    /// Every action that has a default shortcut, by id.
    public static var defaultShortcuts: [String: KeyShortcut] {
        var out: [String: KeyShortcut] = [:]
        for action in all { if let shortcut = action.shortcut { out[action.id] = shortcut } }
        return out
    }

    private typealias K = KeyShortcut
    private static let cmd: KeyModifiers = .command
    private static let shift: KeyModifiers = .shift
    private static let opt: KeyModifiers = .option

    private static let clipParameter = ActionParameter("clip", .clip, "The clip to act on; the selected clip when left out.")

    static let file: [ActionSpec] = [
        ActionSpec("file.export", "Export…", .file, symbol: "square.and.arrow.up", shortcut: K("e", cmd), effect: .interface,
                   summary: "Opens the export settings."),
        ActionSpec("file.import", "Import Media…", .file, symbol: "square.and.arrow.down", shortcut: K("i", cmd),
                   effect: .interface, summary: "Opens the media picker to add videos, pictures and sound."),
        ActionSpec("file.exportFCPXML", "Export for Final Cut Pro / Resolve…", .file, symbol: "film.stack", effect: .interface,
                   summary: "Opens the export for other editors with FCPXML chosen: the timeline and its media, for Final Cut Pro or DaVinci Resolve on a Mac."),
        ActionSpec("file.exportPremiereXML", "Export for Premiere Pro…", .file, symbol: "film.stack", effect: .interface,
                   summary: "Opens the export for other editors with Premiere Pro XML (Final Cut Pro 7 XML) chosen."),
        ActionSpec("file.exportEDL", "Export EDL…", .file, symbol: "list.bullet.rectangle", effect: .interface,
                   summary: "Opens the export for other editors with a CMX 3600 EDL chosen: the first video track and the sound, cuts and dissolves."),
        ActionSpec("file.save", "Save", .file, symbol: "externaldrive", shortcut: K("s", cmd), effect: .navigation,
                   summary: "Writes the project to the device now (it also saves by itself)."),
    ]

    // ⌘V is one key for both kinds of paste (decided when it is pressed): the clips copied in the editor when the
    // clipboard holds them (`edit.copy` put them there last), else the pictures, videos or sound copied in another app.
    static let media: [ActionSpec] = [
        ActionSpec("media.paste", "Paste", .media, symbol: "doc.on.clipboard", shortcut: K("v", cmd),
                   summary: "Pastes the clips copied in the editor over what is at the playhead; or adds the pictures, GIFs, videos or sound copied in another app, at the playhead."),
        ActionSpec("media.replaceEverywhere", "Replace Media Everywhere", .media, symbol: "arrow.triangle.2.circlepath",
                   parameter: ActionParameter("media", .media, "The media item to use instead.", required: true),
                   summary: "Puts a media item in place of every use of the selected clip's media, at the same media times."),
        ActionSpec("media.highlightSubclips", "Make Highlight Subclips", .media, symbol: "star.square.on.square",
                   effect: .background, parameter: highlightMedia,
                   summary: "Finds the best moments in a recording and makes a subclip of each in a new bin \"Highlights\"."),
    ]

    private static let highlightMedia = ActionParameter("media", .media, "The recording; the selected clip's when left out.")

    static let edit: [ActionSpec] = [
        ActionSpec("edit.undo", "Undo", .edit, symbol: "arrow.uturn.backward", shortcut: K("z", cmd), effect: .navigation,
                   summary: "Takes back the last change."),
        ActionSpec("edit.redo", "Redo", .edit, symbol: "arrow.uturn.forward", shortcut: K("z", [.command, .shift]),
                   effect: .navigation, summary: "Makes the change taken back again."),
        ActionSpec("edit.split", "Split at Playhead", .edit, symbol: "scissors", shortcut: K("k", cmd),
                   summary: "Cuts the selected clip at the playhead, or every clip under the playhead when the selected one isn't there."),
        ActionSpec("edit.razor", "Razor All Tracks", .edit, symbol: "scissors.badge.ellipsis", shortcut: K("c"),
                   summary: "Cuts every clip under the playhead, on every unlocked track."),
        ActionSpec("edit.delete", "Delete", .edit, symbol: "trash", shortcut: K(.delete),
                   summary: "Removes the selected clip and leaves a gap."),
        ActionSpec("edit.rippleDelete", "Ripple Delete", .edit, symbol: "trash.slash", shortcut: K(.delete, shift),
                   summary: "Removes the selected clip and closes the gap."),
        ActionSpec("edit.lift", "Lift", .edit, symbol: "rectangle.dashed", shortcut: K(";"),
                   summary: "Removes in to out from every unlocked track, leaving a gap."),
        ActionSpec("edit.extract", "Extract", .edit, symbol: "rectangle.compress.vertical", shortcut: K("'"),
                   summary: "Removes in to out from every unlocked track and closes the gap."),
        ActionSpec("edit.insert", "Insert", .edit, symbol: "arrow.right.to.line", shortcut: K(","),
                   parameter: ActionParameter("media", .media, "The media item to insert (its marked part).", required: true),
                   summary: "Inserts the marked part of a media item at the in mark or the playhead; what follows moves later."),
        ActionSpec("edit.overwrite", "Overwrite", .edit, symbol: "arrow.down.to.line", shortcut: K("."),
                   parameter: ActionParameter("media", .media, "The media item to place (its marked part).", required: true),
                   summary: "Places the marked part of a media item at the in mark or the playhead, over what is there."),
        ActionSpec("edit.selectClipAtPlayhead", "Select Clip at Playhead", .edit, symbol: "cursorarrow.rays",
                   shortcut: K("d"), effect: .navigation,
                   summary: "Selects the topmost clip under the playhead."),
        ActionSpec("edit.deselect", "Deselect", .edit, symbol: "cursorarrow.slash", shortcut: K("a", [.command, .shift]),
                   effect: .navigation, summary: "Clears the selection."),
        ActionSpec("edit.selectAll", "Select All", .edit, symbol: "checklist.checked", shortcut: K("a", cmd),
                   effect: .navigation, summary: "Selects every clip of the timeline."),
        ActionSpec("edit.copy", "Copy", .edit, symbol: "doc.on.doc", shortcut: K("c", cmd), effect: .navigation,
                   summary: "Copies the selected clips (with their linked and grouped clips) to the clipboard."),
        ActionSpec("edit.cut", "Cut", .edit, symbol: "scissors", shortcut: K("x", cmd),
                   summary: "Copies the selected clips to the clipboard and removes them, leaving a gap."),
        ActionSpec("edit.paste", "Paste Clips", .edit, symbol: "doc.on.clipboard",
                   summary: "Pastes the copied clips at the playhead, over what is there."),
        ActionSpec("edit.pasteInsert", "Paste Insert", .edit, symbol: "arrow.right.doc.on.clipboard",
                   shortcut: K("v", [.command, .shift]),
                   summary: "Pastes the copied clips at the playhead; what comes later moves along to make room."),
        ActionSpec("edit.pasteAttributes", "Paste Attributes…", .edit, symbol: "paintbrush", shortcut: K("v", [.command, .option]),
                   parameter: ActionParameter("attributes", .text,
                                              "Which settings, comma-separated: motion, opacity, effects, color, speed, volume, audioEffects, masks, titleStyle, fades, or all. Left out: the screens ask."),
                   summary: "Puts settings of the copied clip (motion, effects, colour, speed…) on the selected clips."),
        ActionSpec("edit.removeAttributes", "Remove Attributes…", .edit, symbol: "paintbrush.slash",
                   parameter: ActionParameter("attributes", .text,
                                              "Which settings, comma-separated (as for Paste Attributes), or all. Left out: the screens ask."),
                   summary: "Puts settings of the selected clips (motion, effects, colour, speed…) back to their defaults."),
        ActionSpec("edit.duplicate", "Duplicate", .edit, symbol: "plus.square.on.square", shortcut: K("d", [.command, .shift]),
                   summary: "Puts copies of the selected clips right after them; what comes later moves along."),
        ActionSpec("edit.group", "Group", .edit, symbol: "square.stack.3d.up", shortcut: K("g", cmd),
                   summary: "Groups the selected clips, so they are selected, moved, trimmed and deleted together."),
        ActionSpec("edit.ungroup", "Ungroup", .edit, symbol: "square.stack.3d.up.slash", shortcut: K("g", [.command, .shift]),
                   summary: "Ungroups the groups the selected clips are in."),
    ]

    static let trim: [ActionSpec] = [
        ActionSpec("trim.rippleStartToPlayhead", "Ripple Trim Start to Playhead", .trim, symbol: "arrow.left.to.line.compact",
                   shortcut: K("q"),
                   summary: "Trims the start of the clip under the playhead to the playhead; what follows moves up."),
        ActionSpec("trim.rippleEndToPlayhead", "Ripple Trim End to Playhead", .trim, symbol: "arrow.right.to.line.compact",
                   shortcut: K("w"),
                   summary: "Trims the end of the clip under the playhead to the playhead; what follows moves up."),
        ActionSpec("trim.rollLeft", "Roll Edit Left", .trim, symbol: "arrow.left.and.line.vertical.and.arrow.right",
                   shortcut: K(.leftArrow, opt),
                   parameter: ActionParameter("frames", .integer, "How many frames.", minimum: 1, maximum: 1000, defaultValue: .integer(1)),
                   summary: "Moves the cut at the end of the selected clip earlier, the next clip starting earlier with it."),
        ActionSpec("trim.rollRight", "Roll Edit Right", .trim, symbol: "arrow.right.and.line.vertical.and.arrow.left",
                   shortcut: K(.rightArrow, opt),
                   parameter: ActionParameter("frames", .integer, "How many frames.", minimum: 1, maximum: 1000, defaultValue: .integer(1)),
                   summary: "Moves the cut at the end of the selected clip later, the next clip starting later with it."),
        ActionSpec("trim.slipLeft", "Slip Left", .trim, symbol: "arrow.left.square",
                   shortcut: K(",", opt),
                   parameter: ActionParameter("frames", .integer, "How many frames.", minimum: 1, maximum: 1000, defaultValue: .integer(1)),
                   summary: "Shows an earlier part of the selected clip's media in the same place."),
        ActionSpec("trim.slipRight", "Slip Right", .trim, symbol: "arrow.right.square",
                   shortcut: K(".", opt),
                   parameter: ActionParameter("frames", .integer, "How many frames.", minimum: 1, maximum: 1000, defaultValue: .integer(1)),
                   summary: "Shows a later part of the selected clip's media in the same place."),
        ActionSpec("trim.slideLeft", "Slide Left", .trim, symbol: "arrow.left.circle",
                   shortcut: K(",", [.option, .shift]),
                   parameter: ActionParameter("frames", .integer, "How many frames.", minimum: 1, maximum: 1000, defaultValue: .integer(1)),
                   summary: "Moves the selected clip earlier between its neighbours, which are trimmed to keep touching it."),
        ActionSpec("trim.slideRight", "Slide Right", .trim, symbol: "arrow.right.circle",
                   shortcut: K(".", [.option, .shift]),
                   parameter: ActionParameter("frames", .integer, "How many frames.", minimum: 1, maximum: 1000, defaultValue: .integer(1)),
                   summary: "Moves the selected clip later between its neighbours, which are trimmed to keep touching it."),
    ]

    static let marks: [ActionSpec] = [
        ActionSpec("marks.in", "Mark In", .marks, symbol: "chevron.left.to.line", shortcut: K("i"),
                   summary: "Marks in at the playhead."),
        ActionSpec("marks.out", "Mark Out", .marks, symbol: "chevron.right.to.line", shortcut: K("o"),
                   summary: "Marks out at the playhead, the frame under it included."),
        ActionSpec("marks.clip", "Mark Clip", .marks, symbol: "rectangle.and.arrow.up.right.and.arrow.down.left",
                   shortcut: K("x"), summary: "Marks in and out around the selected clip."),
        ActionSpec("marks.clearIn", "Clear In", .marks, symbol: "chevron.left", shortcut: K("i", opt),
                   summary: "Takes the in mark away."),
        ActionSpec("marks.clearOut", "Clear Out", .marks, symbol: "chevron.right", shortcut: K("o", opt),
                   summary: "Takes the out mark away."),
        ActionSpec("marks.clear", "Clear In and Out", .marks, symbol: "xmark", shortcut: K("x", opt),
                   summary: "Takes both marks away."),
        ActionSpec("marks.goToIn", "Go to In", .marks, symbol: "arrow.left.to.line", shortcut: K("i", shift),
                   effect: .navigation, summary: "Moves the playhead to the in mark."),
        ActionSpec("marks.goToOut", "Go to Out", .marks, symbol: "arrow.right.to.line", shortcut: K("o", shift),
                   effect: .navigation, summary: "Moves the playhead to the out mark."),
    ]

    static let playback: [ActionSpec] = [
        ActionSpec("playback.playPause", "Play/Pause", .playback, symbol: "playpause", shortcut: K(.space),
                   effect: .navigation, summary: "Plays from the playhead, or stops."),
        ActionSpec("playback.shuttleBackward", "Shuttle Backward", .playback, symbol: "backward", shortcut: K("j"),
                   effect: .navigation, summary: "Plays backward; again for 2×, 4×, 8×."),
        ActionSpec("playback.stop", "Stop", .playback, symbol: "stop", shortcut: K("k"), effect: .navigation,
                   summary: "Stops playing."),
        ActionSpec("playback.shuttleForward", "Shuttle Forward", .playback, symbol: "forward", shortcut: K("l"),
                   effect: .navigation, summary: "Plays forward; again for 2×, 4×, 8×."),
        ActionSpec("playback.stepBackward", "Step Back One Frame", .playback, symbol: "backward.frame",
                   shortcut: K(.leftArrow), effect: .navigation,
                   parameter: ActionParameter("frames", .integer, "How many frames.", minimum: 1, maximum: 100_000, defaultValue: .integer(1)),
                   summary: "Stops and moves the playhead back by frames."),
        ActionSpec("playback.stepForward", "Step Forward One Frame", .playback, symbol: "forward.frame",
                   shortcut: K(.rightArrow), effect: .navigation,
                   parameter: ActionParameter("frames", .integer, "How many frames.", minimum: 1, maximum: 100_000, defaultValue: .integer(1)),
                   summary: "Stops and moves the playhead forward by frames."),
        ActionSpec("playback.stepBackward5", "Step Back Five Frames", .playback, symbol: "backward.end.alt",
                   shortcut: K(.leftArrow, shift), effect: .navigation, summary: "Moves the playhead back five frames."),
        ActionSpec("playback.stepForward5", "Step Forward Five Frames", .playback, symbol: "forward.end.alt",
                   shortcut: K(.rightArrow, shift), effect: .navigation, summary: "Moves the playhead forward five frames."),
        ActionSpec("playback.previousEdit", "Previous Edit Point", .playback, symbol: "arrow.up.to.line",
                   shortcut: K(.upArrow), effect: .navigation,
                   summary: "Moves the playhead to the previous place a clip starts or ends."),
        ActionSpec("playback.nextEdit", "Next Edit Point", .playback, symbol: "arrow.down.to.line",
                   shortcut: K(.downArrow), effect: .navigation,
                   summary: "Moves the playhead to the next place a clip starts or ends."),
        ActionSpec("playback.goToStart", "Go to Start", .playback, symbol: "backward.end", shortcut: K(.home),
                   effect: .navigation, summary: "Moves the playhead to the start."),
        ActionSpec("playback.goToEnd", "Go to End", .playback, symbol: "forward.end", shortcut: K(.end),
                   effect: .navigation, summary: "Moves the playhead to the end."),
        ActionSpec("playback.goToTime", "Go to Time", .playback, symbol: "clock", effect: .navigation,
                   parameter: ActionParameter("time", .time, "Where on the timeline.", minimum: 0, required: true),
                   summary: "Moves the playhead to a time of the timeline."),
    ]

    static let markers: [ActionSpec] = [
        ActionSpec("markers.add", "Add Marker", .markers, symbol: "bookmark", shortcut: K("m"),
                   parameter: ActionParameter("name", .text, "The marker's name.", defaultValue: .text("")),
                   summary: "Adds a marker at the playhead."),
        ActionSpec("markers.next", "Next Marker", .markers, symbol: "chevron.forward.2", shortcut: K("m", shift),
                   effect: .navigation, summary: "Moves the playhead to the next marker."),
        ActionSpec("markers.previous", "Previous Marker", .markers, symbol: "chevron.backward.2",
                   shortcut: K("m", [.command, .shift]), effect: .navigation,
                   summary: "Moves the playhead to the previous marker."),
        ActionSpec("markers.remove", "Remove Marker", .markers, symbol: "bookmark.slash", shortcut: K("m", opt),
                   parameter: ActionParameter("marker", .marker, "The marker; the one at the playhead when left out."),
                   summary: "Removes a marker."),
        ActionSpec("markers.addSceneMarkers", "Add Markers at Scene Changes", .markers, symbol: "bookmark.square",
                   effect: .background, parameter: clipParameter,
                   summary: "Finds the cuts between shots in a video clip and puts a marker at each."),
        ActionSpec("markers.addHighlightMarkers", "Add Highlight Markers", .markers, symbol: "star.square",
                   effect: .background, parameter: clipParameter,
                   summary: "Finds the best moments in a clip's recording (shots, shouts, excited words) and puts a marker at each."),
    ]

    static let clip: [ActionSpec] = {
        var list: [ActionSpec] = [
            ActionSpec("clip.unlink", "Unlink", .clip, symbol: "link.badge.plus", shortcut: K("l", cmd),
                       summary: "Unlinks the selected clip from its picture or sound."),
            ActionSpec("clip.freezeFrame", "Freeze Frame", .clip, symbol: "snowflake",
                       parameter: ActionParameter("seconds", .number, "How long the still lasts.", minimum: 0.1, maximum: 600,
                                                  defaultValue: .number(2)),
                       summary: "Holds the frame under the playhead as a still."),
            ActionSpec("clip.stabilize", "Stabilise", .clip, symbol: "camera.metering.center.weighted", effect: .background,
                       parameter: clipParameter, summary: "Analyses a video clip's shake and steadies it."),
            ActionSpec("clip.removeStabilization", "Remove Stabilisation", .clip, symbol: "camera.metering.none",
                       parameter: clipParameter, summary: "Takes a clip's stabilisation away."),
            ActionSpec("clip.blurFaces", "Blur Faces", .clip, symbol: "face.dashed", effect: .background,
                       parameter: clipParameter, summary: "Finds every face in a video clip and blurs it, following it."),
            ActionSpec("clip.autoReframe", "Auto Reframe", .clip, symbol: "crop", effect: .background,
                       parameter: clipParameter,
                       summary: "Fills the frame with the clip and keeps its subject in the middle (for vertical video)."),
            ActionSpec("clip.resetColor", "Reset Colour", .clip, symbol: "paintpalette",
                       summary: "Puts the selected clip's colour (correction, look and grade) back to none."),
            ActionSpec("clip.sceneEditDetection", "Scene Edit Detection", .clip, symbol: "rectangle.split.3x1",
                       effect: .background, parameter: clipParameter,
                       summary: "Finds the cuts between shots in a video clip and splits it there, its sound too."),
            ActionSpec("clip.replaceWithMedia", "Replace with Clip", .clip, symbol: "arrow.left.arrow.right.square",
                       parameter: ActionParameter("media", .media, "The media item to use, from its source in mark.", required: true),
                       summary: "Puts a media item in the selected clip's place, keeping its effects, keyframes, colour, speed and length."),
            ActionSpec("clip.resetLayout", "Reset Layout", .clip, symbol: "arrow.up.left.and.arrow.down.right",
                       summary: "Puts the selected clip back to the whole frame: no layout position, scale or crop."),
        ]
        for layout in SplitLayout.allCases {
            list.append(ActionSpec("clip.layout.\(layout.rawValue)", "Split Screen: \(layout.title)", .clip,
                                   symbol: layout.symbol,
                                   summary: "Arranges the clips under the playhead (top track first) \(layout.title.lowercased())."))
        }
        for corner in LayoutCorner.allCases {
            list.append(ActionSpec("clip.pip.\(corner.rawValue)", "Picture in Picture: \(corner.title)", .clip, symbol: "pip",
                                   summary: "Shrinks the selected clip into the \(corner.title.lowercased()) corner over what is under it."))
        }
        for fit in FitMode.allCases {
            list.append(ActionSpec("clip.fit.\(fit.rawValue)", "Fit: \(fit.title)", .clip, symbol: "aspectratio",
                                   summary: "Sizes the selected clip's picture to the frame: \(fit.title.lowercased())."))
        }
        return list
    }()

    static let speed: [ActionSpec] = {
        var list: [ActionSpec] = [
            ActionSpec("speed.set", "Set Speed", .speed, symbol: "speedometer",
                       parameter: ActionParameter("speed", .number, "1 is normal, 0.5 half speed, 2 double.",
                                                  minimum: Project.speedRange.lowerBound,
                                                  maximum: Project.speedRange.upperBound, required: true),
                       summary: "Plays the selected clip at one steady speed."),
            ActionSpec("speed.normal", "Normal Speed", .speed, symbol: "1.circle", summary: "Back to 1× on the selected clip."),
            ActionSpec("speed.half", "Half Speed", .speed, symbol: "tortoise", summary: "0.5× on the selected clip."),
            ActionSpec("speed.double", "Double Speed", .speed, symbol: "hare", summary: "2× on the selected clip."),
            ActionSpec("speed.reverse", "Reverse", .speed, symbol: "arrow.uturn.left.circle",
                       parameter: ActionParameter("on", .flag, "Backwards (true) or forwards again (false); switches when left out."),
                       summary: "Plays the selected clip backwards, or forwards again."),
            ActionSpec("speed.clearRamp", "Remove Speed Ramp", .speed, symbol: "line.diagonal",
                       summary: "Back to one steady speed on the selected clip."),
        ]
        for preset in SpeedRampPreset.allCases {
            list.append(ActionSpec("speed.ramp.\(preset.rawValue)", "Speed Ramp: \(preset.title)", .speed,
                                   symbol: "chart.line.uptrend.xyaxis",
                                   summary: "Puts the \(preset.title.lowercased()) speed ramp on the selected clip."))
        }
        return list
    }()

    static let effects: [ActionSpec] = EffectPreset.builtIn.map { preset in
        ActionSpec("effects.preset.\(preset.id)", preset.name, .effects, symbol: "sparkles",
                   parameter: clipParameter,
                   summary: "Adds the \(preset.name) effects to a clip" + (preset.isTimed ? ", starting at the playhead." : "."))
    }

    static let transitions: [ActionSpec] = {
        var list: [ActionSpec] = [
            ActionSpec("transitions.default", "Apply Default Transition", .transitions, symbol: "square.on.square",
                       shortcut: K("d", cmd),
                       summary: "A one-second cross dissolve into the selected clip from the clip it touches before it."),
            ActionSpec("transitions.remove", "Remove Transition", .transitions, symbol: "square.slash",
                       summary: "Takes away the transition into the selected clip."),
        ]
        for kind in TransitionKind.allCases {
            list.append(ActionSpec("transitions.\(kind.rawValue)", kind.title, .transitions, symbol: "square.on.square.dashed",
                                   parameter: ActionParameter("seconds", .number, "How long it lasts.", minimum: 0.05, maximum: 10,
                                                              defaultValue: .number(1)),
                                   summary: "A \(kind.title.lowercased()) transition into the selected clip."))
        }
        return list
    }()

    static let text: [ActionSpec] = [
        ActionSpec("text.addTitle", "Add Title", .text, symbol: "textformat", shortcut: K("t", cmd),
                   parameter: ActionParameter("text", .text, "The title's words.", defaultValue: .text("Title")),
                   summary: "Adds a title at the playhead on an upper video track."),
        ActionSpec("text.captions", "Generate Captions", .text, symbol: "captions.bubble", effect: .background,
                   summary: "Listens to the timeline's speech and puts it on as captions."),
        ActionSpec("text.captionsFromTranscript", "Captions from Transcript", .text, symbol: "text.bubble",
                   effect: .background,
                   summary: "Puts the timeline's transcript on as captions, each speaker in their own colour."),
        ActionSpec("text.captionMode", "Recut Captions", .text, symbol: "rectangle.split.3x1",
                   parameter: ActionParameter("mode", .choice, "Full lines, short phrases or one word at a time.",
                                              choices: CaptionMode.allCases.map(\.rawValue),
                                              defaultValue: .choice(CaptionMode.shortPhrases.rawValue)),
                   summary: "Cuts the selected (or top) captions track again, keeping fixes typed into it."),
        ActionSpec("text.bleepMarkers", "Mark Swear Words", .text, symbol: "exclamationmark.bubble",
                   summary: "Puts a red marker where each swear word of the top captions track is said."),
    ]

    static let color: [ActionSpec] = [
        ActionSpec("color.auto", "Auto Colour", .color, symbol: "wand.and.stars", effect: .background,
                   summary: "Balances the selected clip's exposure and colour."),
        ActionSpec("color.resetGrade", "Reset Grade", .color, symbol: "circle.lefthalf.filled",
                   summary: "Takes the selected clip's grade (wheels and curves) away; correction and look stay."),
    ]

    private static let lufs = ActionParameter("lufs", .number, "The loudness to reach: −14 streaming, −16 podcast, −23 broadcast.",
                                              minimum: LoudnessTarget.customRange.lowerBound,
                                              maximum: LoudnessTarget.customRange.upperBound, defaultValue: .number(-14))

    static let audio: [ActionSpec] = [
        ActionSpec("audio.autoCensor", "Auto Censor…", .audio, symbol: "speaker.slash", effect: .interface,
                   summary: "Review words to bleep or mute and mask in timed captions."),
        ActionSpec("audio.normalizeClip", "Normalise Clip Loudness", .audio, symbol: "speaker.wave.2", effect: .background,
                   parameter: lufs, summary: "Brings the selected clip's sound to a loudness."),
        ActionSpec("audio.normalizeMix", "Normalise Mix Loudness", .audio, symbol: "speaker.wave.3", effect: .background,
                   parameter: lufs, summary: "Brings the whole mix to a loudness with the master fader."),
        ActionSpec("audio.voiceOver", "Record Voice-Over", .audio, symbol: "mic", shortcut: K("r", [.command, .shift]),
                   effect: .background, summary: "Starts recording a voice-over at the playhead, or stops and places it."),
        ActionSpec("audio.detectBeats", "Detect Beats", .audio, symbol: "metronome", effect: .background,
                   parameter: clipParameter, summary: "Finds the tempo, beats and bars of the selected clip's music."),
        ActionSpec("audio.snapToBeats", "Snap to Beats", .audio, symbol: "metronome.fill", effect: .navigation,
                   parameter: ActionParameter("on", .flag, "On or off; switches when left out."),
                   summary: "Lets dragged clips and edges snap to the music's beats."),
        ActionSpec("audio.beatMarkers", "Add Beat Markers", .audio, symbol: "bookmark.circle",
                   parameter: beats, summary: "Puts a marker on every beat (or every few) of the selected music clip."),
        ActionSpec("audio.cutToBeats", "Cut to the Beat", .audio, symbol: "scissors.circle", parameter: beats,
                   summary: "Trims the selected clip and the ones after it on its track so every cut lands on a beat."),
        ActionSpec("audio.splitAtBeats", "Split at Beats", .audio, symbol: "square.split.2x1", parameter: beats,
                   summary: "Cuts the selected clip on the music's beats."),
        ActionSpec("audio.remix", "Remix Music", .audio, symbol: "music.note.list", effect: .background,
                   parameter: ActionParameter("to", .choice, "Where the music should end: the video's end, the playhead or the out mark.",
                                              choices: ["videoEnd", "playhead", "marks"], defaultValue: .choice("videoEnd")),
                   summary: "Cuts and rejoins the selected song on the beat so it ends naturally where the video ends (or loops it longer)."),
        ActionSpec("audio.syncBySound", "Sync by Sound", .audio, symbol: "waveform.path.badge.plus", effect: .background,
                   parameter: ActionParameter("clip", .clip, "The clip to line up with; the one playing beside the selected clip when left out."),
                   summary: "Moves the selected clip so its sound lines up with another recording of the same moment."),
        ActionSpec("audio.removeSilences", "Remove Silences", .audio, symbol: "waveform.badge.minus", effect: .background,
                   parameter: ActionParameter("threshold", .number, "Quieter than this (dB) is silence.",
                                              minimum: SilenceSettings.thresholdRange.lowerBound,
                                              maximum: SilenceSettings.thresholdRange.upperBound, defaultValue: .number(-40)),
                   summary: "Cuts out the quiet stretches (between the marks, else everywhere) and closes the gaps."),
        ActionSpec("audio.enhanceVoice", "Enhance Voice", .audio, symbol: "waveform.and.mic",
                   parameter: ActionParameter("strength", .number, "How much: 0 untouched, 1 the whole clean-up.",
                                              minimum: 0, maximum: 1, defaultValue: .number(VoiceEnhancer.defaultStrength)),
                   summary: "Cleans up the selected clip's voice in one go: hum, rumble, noise, echo, muddiness, harsh s sounds and uneven level."),
        ActionSpec("audio.makeVoiceLevel", "Make Voice Level", .audio, symbol: "dial.medium", effect: .background,
                   parameter: ActionParameter("lufs", .number, "The loudness to reach; −16 suits speech.",
                                              minimum: VoiceLevel.targetRange.lowerBound,
                                              maximum: VoiceLevel.targetRange.upperBound,
                                              defaultValue: .number(VoiceLevel.defaultTarget)),
                   summary: "Sets the gain of the selected voice clips so they all reach the same loudness."),
    ] + SoundMood.allCases.map { mood in
        ActionSpec("audio.mood.\(mood.rawValue)", "Sound Mood: \(mood.title)", .audio, symbol: mood.symbol,
                   parameter: clipParameter,
                   summary: "Adds the \(mood.title.lowercased()) sound mood to the selected clip's sound: \(mood.summary)")
    }

    private static let beats = ActionParameter("beats", .integer, "How many beats apart.", minimum: 1, maximum: 64,
                                               defaultValue: .integer(1))

    static let tracks: [ActionSpec] = [
        ActionSpec("tracks.addVideo", "Add Video Track", .tracks, symbol: "plus.rectangle.on.rectangle",
                   summary: "Adds a video track on top."),
        ActionSpec("tracks.addAudio", "Add Audio Track", .tracks, symbol: "plus.square.on.square",
                   summary: "Adds an audio track."),
    ]

    static let sequence: [ActionSpec] = [
        ActionSpec("sequence.nest", "Nest", .sequence, symbol: "square.stack.3d.down.right",
                   summary: "Turns the selected clip and its linked clips into one compound clip."),
        ActionSpec("sequence.unnest", "Unnest", .sequence, symbol: "square.stack.3d.up.slash",
                   summary: "Puts the selected compound clip's content back on the timeline."),
        ActionSpec("sequence.open", "Open Nested Sequence", .sequence, symbol: "arrow.down.right.square",
                   effect: .navigation, parameter: clipParameter, summary: "Edits a compound clip's sequence on its own timeline."),
        ActionSpec("sequence.close", "Close Nested Sequence", .sequence, symbol: "arrow.up.left.square",
                   effect: .navigation, summary: "Back to the timeline the nested sequence was opened from."),
        ActionSpec("sequence.adjustmentLayer", "Add Adjustment Layer", .sequence, symbol: "square.3.layers.3d",
                   summary: "Adds an adjustment layer at the playhead: its effects and colour act on everything under it."),
        ActionSpec("sequence.assembleHighlights", "Assemble Highlights", .sequence, symbol: "star.leadinghalf.filled",
                   effect: .background, parameter: highlightMedia,
                   summary: "Finds the best moments in a recording and puts them in order in a new sequence, with short crossfades."),
    ]

    static let transcript: [ActionSpec] = [
        ActionSpec("transcript.transcribe", "Transcribe Timeline", .transcript, symbol: "text.bubble", effect: .background,
                   summary: "Writes down what is said in every media file on the timeline."),
        ActionSpec("transcript.removeFillers", "Remove Filler Words", .transcript, symbol: "text.badge.minus",
                   effect: .background, summary: "Cuts out \"um\", \"uh\" and long silences, from the transcripts."),
    ]

    static let view: [ActionSpec] = [
        ActionSpec("view.zoomIn", "Zoom In", .view, symbol: "plus.magnifyingglass", shortcut: K("="), effect: .interface,
                   summary: "Zooms the timeline in around the playhead."),
        ActionSpec("view.zoomOut", "Zoom Out", .view, symbol: "minus.magnifyingglass", shortcut: K("-"), effect: .interface,
                   summary: "Zooms the timeline out around the playhead."),
        ActionSpec("view.zoomToFit", "Zoom to Sequence", .view, symbol: "arrow.left.and.right.square", shortcut: K("\\"),
                   effect: .interface, summary: "Shows the whole timeline."),
        ActionSpec("view.commandPalette", "Command Palette…", .view, symbol: "command", shortcut: K("p", [.command, .shift]),
                   effect: .interface, summary: "Opens a searchable list of every action."),
        ActionSpec("view.shortcuts", "Keyboard Shortcuts…", .view, symbol: "keyboard", shortcut: K("k", [.command, .option]),
                   effect: .interface, summary: "Opens the shortcuts editor."),
    ]
}
