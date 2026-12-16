# Windows vs iPad: gap list (Dec 15, 2026)

Checked by reading `App/Sources/UI`, `App/Sources/Engine/EditorModel*.swift`, `Core/.../ActionList.swift` against
`Windows/app/src` and `Windows/core`, and against the open branches. Sizes: **S** = under ~150 lines, Windows/app ui only;
**M** = a screen plus some glue or a small core addition; **L** = new core module, engine or render work.

## What the branches change
- Already in main (nothing left on the branch): `win-screens`, `win-core-analysis`, `win-gpu-decode`, `win-mixer-nesting-ui`, `win-looks-core`.
  (HANDOVER.md still lists some as in progress; that is stale.)
- `win-core-edits`: **core only** (groups, clipboard, paste attributes, replace clip, bins, graphics, transcript, stills) plus group/ungroup in the
  right-click menu and Ctrl+click select. No screens for bins, transcripts, graphics, replace, paste attributes yet.
- `win-gpu-render`: VHS on the graphics card. `win-e2e`: self-test only.
- `claude/win-docking` and `claude/win-design` do not exist, so panel docking has no work in progress.

## Top 15 gaps, ranked by how much an editor would miss them
| # | Gap | State | Size | Where / note |
|---|---|---|---|---|
| 1 | On-preview handles for position, scale, rotation (MotionOverlay) | missing; sliders only | M | `ui/preview.rs`; desktop: corner handles + Ctrl+wheel to scale |
| 2 | Masks: add, edit, remove, on-preview shape handles | missing UI; renders, core has it | M | `render/masks.rs`, `core/masks.rs` |
| 3 | Lift / Extract / Insert / Overwrite and three-point edit with a source monitor | core has `marks.rs`, no action, menu or key | S (lift/extract), L (source monitor) | `core/marks.rs` |
| 4 | Effect picker offers 9 of 24 effects (gaming and short-form effects missing) | partial | S | `editor.rs:562 EFFECT_KINDS`, `ui/effects.rs` |
| 5 | Audio effect stack (EQ, compressor, reverb, denoise, de-ess, hum) and voice enhance | engine plays them; no inspector UI | M | `media/audio_fx/` |
| 6 | Blend mode picker, freeze frame, speed ramps, slow-motion quality | renders / core fields exist; no controls | S | `ui/inspector.rs`, core `speed_ramp`, `freeze` |
| 7 | Bins / folders, smart bins, ratings, subclips, usage counts in the media panel | flat list; core on `win-core-edits` | M | `ui/media_bin.rs` |
| 8 | Edit by transcript (select words, delete, filler words, pauses) | missing; core on `win-core-edits` | L | `analysis/speech.rs` |
| 9 | Split-screen, picture-in-picture, facecam layouts | core has `layouts.rs`, no UI | S-M | `core/layouts.rs` |
| 10 | Group / Ungroup, Paste Attributes, Replace with Clip, Paste Insert | on `win-core-edits` (group only wired) | M | branch `win-core-edits` |
| 11 | Command palette (Ctrl+Shift+P, run any action by name) | missing; shortcuts window only lists | M | `ui/keys_window.rs`, `ui/shortcuts.rs` |
| 12 | Still / frame export and animated GIF/APNG; archive export/import; project versions; recovery | core has them, no screens | M each | `core/still_export.rs`, `core/archive/` |
| 13 | Export to Final Cut / Premiere / EDL; chapters; burn-in or soft subtitles | import only | M-L | `core/import/` |
| 14 | Graphic templates, shape layers, title style presets | missing; core on `win-core-edits` | M-L | `ui/titles.rs` |
| 15 | Relink for a moved project; trim readout while dragging; microphone picker; marquee select | missing | S each | `ui/project_import.rs`, `timeline/mod.rs`, `ui/voice_over.rs` |

Also missing, lower priority: panel docking/floating/drag between panels (L, impact 2-3), auto duck, sound moods, music remix,
submixes and sends, highlights finder, face blur, auto reframe, auto censor, caption translation, background removal (cutout crate has no UI),
spatial keyframes / motion path, keyframe copy/paste, export queue, safe zones.

## Gestures with a desktop equivalent
Pinch zoom = Ctrl+wheel (done). Long-press = right-click (done). Copy-drag = Alt+drag (done). Media drag-and-drop to the timeline (done).
Shortcut rebinding (done). **Not yet:** marquee select (drag on empty lane), drag panels between areas, drag an effect onto a clip,
mask/motion handles on the preview. Photos browser and Nearby transfer are not needed on desktop.

## Shortcut notes
`core/key_shortcuts.rs` (158 ids, mirrors ActionList) is not used by the app, which has its own 87-variant `Action` enum and a Premiere-style keymap,
so ids and saved shortcuts differ from iPad, and the port is stale (no FCPXML/EDL, highlights, remix, mood, auto-censor ids).
Differences: Export Ctrl+M (iPad Cmd+E); C = razor tool (iPad C = razor all tracks). No key yet for Duplicate, Voice-over, Remove marker, Clear In / Clear Out.

## Gap table by area
Only gaps (rows where Windows is partial or missing) are listed; 128 features are already present. Source slices: UI A-L, UI M-Z, Engine, Actions (some rows overlap).

### editing
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| edit.lift (;) / edit.extract (') | missing in UI | core has `Project::lift/extract` (`core/src/marks.rs`); no action, menu or key in app | S | 5 |
| edit.insert (,) / edit.overwrite (.) with source marks (three-point edit) | missing in UI | core `source_edit`, `set_source_in/out` in `marks.rs`; no app caller (`grep source_edit app/src` empty) | M (source monitor/marks UI) | 5 |
| Paste "Insert" vs "Overwrite" choice (ClipEditMenu alert) | partial: paste only overwrites at playhead; no insert (ripple) paste | ui/clipboard.rs:2 | S | 4 |
| sourceMarks / markSourceIn / markSourceOut / insertSource / overwriteSource / fitToFill (source monitor three-point edit) | missing UI; core-only (`source_edit`, `set_source_in/out`, SourceEditMode in core/marks.rs, nothing in app) | core/src/marks.rs; no app code. No source viewer/monitor exists | L (needs a source monitor panel) | 4 |
| setSpeedRamp / applySpeedRampPreset / clearSpeedRamp | missing UI; core-only (`speed_ramp` field, SpeedRampPreset in model.rs; render_cache/plan.rs and audio_fx/loudness.rs read it; no editing screen or graph) | core/src/model.rs, remap.rs; no ui | M | 4 |
| freezeFrame | missing UI; core-only (`clip.freeze` read by timeline draw and render) | core/model.rs; no command in ui | S | 4 |
| applySplitLayout / applyPictureInPicture / applyFacecam / applyFacecamSplit / resetLayout / layoutCells / suggestFaceBox | missing UI; core-only (core/layouts.rs, tested against Swift; zero app references) | core/src/layouts.rs | M | 4 |
| edit.group / edit.ungroup (Cmd+G / Cmd+Shift+G) | missing as action; core model has no group id on main | core `groups.rs` + app wiring in `claude/win-core-edits` (unmerged: right-click group/ungroup, Ctrl+click selection) | M (menu items + keys; core on branch) | 4 |
| Group / Ungroup of selection | partial: multi-select + move_group exist; no Group/Ungroup command or UI. core groups.rs in progress | ui/multi_select.rs; branch win-core-edits (core only) | S (UI) | 3 |
| Link clips / Unlink clips (ClipLinks picker: choose clips to edit together) | partial: Unlink and Detach audio present; no "Link clips" (choose a partner) | ui/inspector.rs, timeline menu_ui | S | 3 |
| Copy / Paste / Remove clip Attributes (ClipAttributesSheet) | missing in UI; core attributes.rs in progress | branch win-core-edits (core only) | M | 3 |
| Clip actions menu / action list (ClipEditMenu: Find highlights, Remix to length) | partial: right-click clip menu has split/cut/copy/dup/speed/beats/scenes/silences/transition/unlink/nest/delete; no highlights/remix | ui/timeline/mod.rs:700 | - | 3 |
| Cut/transition picker on a cut (CutPicker: kind, length, custom curve, remove) | partial: Effects tab transitions + right-click "Add transition" (cross dissolve 1s) + inspector Transition length; no curve editor, no preview. 24 kinds in core | ui/effects.rs, ui/inspector.rs, core/transitions.rs | S | 3 |
| Command palette (CommandPalette: search every command, argument prompts, media picker) | missing; closest: Keyboard shortcuts window with search (ui/keys_window.rs), no run-from-search | none (keys_window.rs only lists) | M | 3 |
| pasteAttributes / removeAttributes | missing | core only on `win-core-edits` (attributes.rs) | M after core lands | 3 |
| groupSelection / ungroupSelection / groupedClips | partial: core + timeline + right-click menu on win-core-edits only; not on main | `win-core-edits` (editor.rs, ui/timeline/mod.rs) | done on branch | 3 |
| replaceClip / replaceClipMatchingFrame / replaceMediaEverywhere / canReplaceClip | missing | core only on `win-core-edits` (replace.rs) | M after core lands | 3 |
| setSlowMotionQuality (frame sampling / blending / optical flow) | done in the export: export/tween.rs mixes a slowed clip's frames, render/flow.rs (processor) and render/gpu/flow.rs (card) find the motion; self-test "slow motion" | the preview still shows frame sampling | S | 3 |
| edit.copy / cut / paste, media.paste (system clipboard media) | partial: clip copy/cut/paste yes; pasting pictures/video/sound from other apps no | `ui/clipboard.rs`, `ui/multi_select.rs`; core clipboard module in branch | S | 3 |
| edit.pasteInsert (Cmd+Shift+V) | missing | none; core clipboard in `claude/win-core-edits` (unmerged) | S after core-edits | 3 |
| edit.pasteAttributes / edit.removeAttributes | missing | none; core `attributes.rs` in `claude/win-core-edits` (unmerged, no UI) | M (attribute picker dialog) | 3 |
| marks.in / out / clip / clearIn / clearOut / clear / goToIn / goToOut | partial: MarkIn, MarkOut, ClearInOut present; no Mark Clip, no separate clears, no Go to In/Out | `Action::MarkIn/MarkOut/ClearInOut`; core `mark_clip` unused | S | 3 |
| trim.rollLeft/Right, slipLeft/Right, slideLeft/Right (nudge by N frames from keys) | partial: roll/slip/slide by mouse tools only, no keyboard nudge actions | `ui/timeline/mod.rs` Tool::Roll/Slip/Slide; core `trim_tools.rs` | S | 3 |
| media.replaceEverywhere / clip.replaceWithMedia (Replace with Clip) | missing | none; core `replace.rs` in `claude/win-core-edits` (unmerged, no UI) | M | 3 |
| Find highlights (ClipAnalysisTools: threshold list, make subclips, add markers, assemble new sequence, kill-feed watching) | missing; no core | none | L | 2 |
| Remix to length (music, duration, end at beat/crossfade) | missing; only maths in media/maths.rs unrelated | none | M | 2 |
| Separate / merge audio tracks of a clip (ClipAnalysisTools "Audio track") | missing (only Detach audio of whole clip) | none | M | 2 |
| linkSelection / unlinkSelection / soundClip / linkedClips | partial: unlink and detach audio present; no "link selected clips" command | editor.rs `detach_or_unlink_selection`; core edits.rs `unlink` only | S | 2 |
| searchActions (command palette) | missing; shortcuts window searches, but no palette to run an action by name | ui/keys_window.rs | S | 2 |
| edit.selectClipAtPlayhead (D) | missing | none | S | 2 |

### timeline
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| Long-press empty area = marquee select | missing (no marquee/rubber band; Ctrl/Shift click only) | none | S | 3 |
| Keyframe graph sheet: value graph, bezier handles, interpolation, copy/paste keyframe, along-path motion (KeyframeGraphSheet/Plot) | partial: ui/value_graph.rs (value + speed over clip, move keyframe) and ui/curve_editor.rs (colour curves); no bezier handles, no copy/paste keyframe, no motion path | ui/value_graph.rs, core/easing.rs | M | 3 |
| Trim readout: timecode panel replacing the ruler while trimming (TrimReadout) | MISSING (no timecode/duration readout during trim; only snap line) | none | S | 3 |
| Panel arrangement: drag panels between sequence/browser/monitor, float, dock, bring to front, restore layout (EditorView drop, FloatingPanel, PanelDrag/Arrangement) | missing: fixed panel layout, splitter resize, show/hide, Reset layout only; no drag-and-drop panels, no floating windows. No docking branch exists | ui/layout.rs (sizes only) | L | 2 |
| Effect Controls floating window (EffectControlsWindow) | partial: Effect Controls is a right-hand tab, close button, not a separate window | ui/editor_screen.rs | S | 2 |
| playback.goToTime (timecode entry) | missing as action (check timecode field in preview) | none as action | S | 2 |
| markers.remove (Opt+M at playhead) | partial: remove via marker UI, no action/key | `editor.rs::remove_marker` | S | 2 |
| markers.addSceneMarkers | missing in UI | core `scenes.rs::add_scene_markers`; `ui/detect.rs` offers split at scene cuts only | S | 2 |
| markers.addHighlightMarkers, media.highlightSubclips, sequence.assembleHighlights | missing | none (no highlight finder anywhere in Windows) | L | 2 |
| audio.snapToBeats (toggle) | missing | core `beat_snap_points` exists, no toggle in app | S | 2 |

### media
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| Add media from Files / Photos / Stickers (EditorTools) | partial: Import media (Ctrl+I, drop); no sticker concept, no Photos (n/a) | ui/media_bin.rs, editor_screen.rs | - | 4 |
| Project bin browser: bin folders, saved searches, usage counts, add at playhead (ProjectBinBrowser) | PARTIAL: flat list with search and kind icons, double-click/drag to place. Missing folders/bins, smart bins, usage counts. Core bins.rs in progress | ui/media_bin.rs; branch win-core-edits (core only) | M | 4 |
| Relink media view: missing-file list, Locate per file, Find all in folder (RelinkMediaView) | PARTIAL: only after importing another editor's project ("Find missing files..." in a picked folder). No relink for a project whose media moved, no per-file Locate | ui/project_import.rs; core import/relink.rs | S | 4 |
| binContents / addBin / renamePanelItem / moveToBin / removeBin / smartBin / searchMedia | missing: Windows media bin is a flat list (Name, Length) | `win-core-edits` has core bins.rs (1.1k lines); no screen yet | M after core lands | 4 |
| makeSubclip(s) / setSubclipRange / sourceEditItem | missing | bins.rs on `win-core-edits` | M after core | 3 |
| relink (single media) / relinkMatchingFiles / previewProjectImport | partial: "Find missing files" exists for imported projects; no relink for a normal project's offline media | ui/project_import.rs, core import/relink.rs | S | 3 |
| project-bin organisation (bins, labels, ratings) | missing (iPad Bins.swift, outside this slice) | core `bins.rs` in `claude/win-core-edits` (unmerged, no UI) | L | 3 |
| Beat controls: detect, mark every beat/downbeats, clear beats, snap to beats (BeatControls) | partial: Detect beats dialog (markers, downbeats only, cut to beats, trim to whole beats); no "clear beats" nor snap-to-beats while dragging | ui/detect.rs, core/beats.rs | S | 2 |
| setLabel / setRating / setFlag / setNotes | missing | bins.rs on `win-core-edits`; MediaItem has no fields for them on main | M after core | 2 |
| whereUsed / usageCount / removeUnusedMedia | missing | remove-unused in `win-core-edits` core (commit 1606c10); no UI | S after core | 2 |
| needsOptimizing / optimizeMedia (MediaOptimizer) | missing | none | M | 2 |
| fillMediaDetails / MediaDetailsReader (media info sheet) | missing (probe exists: media/windows/probe.rs) | media/windows/probe.rs | S | 2 |
| detectScenes / sceneCuts / analyseScenes / sceneShots / markShot / makeShotSubclips | partial: "Split at scene cuts" present; no scene markers-only, no shots-to-subclips | ui/detect.rs, analysis/scenes.rs, core scenes.rs (has `add_scene_markers`) | S (markers button) | 2 |
| findHighlights / highlights / assembleHighlights / makeHighlightSubclips / markHighlights | missing (Swift Highlights.swift, HighlightAnalysis) | none | L | 2 |
| Media tile with Animated badge (MediaTile) | PARTIAL (kind icon/colour; no animated badge; animated media itself unverified) | ui/media_bin.rs | S | 1 |
| clearCaches / waveformFolder | missing UI for clearing caches (render files can be deleted) | ui/render_cache_ui.rs only | S | 1 |

### effects
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| Mask controls: add rect/ellipse mask, per-mask list, remove, invert, rotation, feather/size/position sliders, blend mode picker, Follow-size toggle (MaskControls) | MISSING in UI. Masks render in preview/export and core has add_mask/remove_mask/blend; only tracking.rs can target an existing mask. No way to create or edit one | render/masks.rs, core/src/masks.rs; ui: none (tracking.rs lists masks only) | M | 5 |
| On-preview mask overlay: drag/pinch/twist shape on picture (MaskOverlay) | MISSING (preview.rs only allocates a play button; no handle drawing/dragging) | none | M | 5 |
| Motion overlay: show clip bounds, on-preview position/scale/rotation handles, keyframe from handles, "Show clip in preview" (MotionOverlay) | MISSING. Position/scale/rotation only by typed/slider values in inspector.rs; tracking box overlay is the only preview interaction | none (ui/inspector.rs numbers only) | M | 5 |
| on-canvas transform handles / drag in preview | missing: preview has no drag handles; Scale/Position/Rotation only as sliders | ui/preview.rs | L | 5 |
| Effect stack: add, reorder (drag), enable, remove, presets (EffectStack) | partial: add/remove/toggle/move buttons, effect presets menu; only 9 of 24 effects offered | ui/effects.rs, inspector.rs, editor.rs:562 EFFECT_KINDS | S | 4 |
| Mask controls + on-preview mask overlay (MaskControls, MaskOverlay, RotoscopeInspector) | missing UI (render/masks.rs and core/masks.rs exist; tracking.rs only can drive a mask) | render/masks.rs, core/masks.rs | L | 4 |
| Motion overlay on preview (drag/scale/rotate handles; MotionOverlay) | partial: Position/Scale/Rotation/Opacity in inspector (Motion); no on-preview handles (not in my files, check slice M) | ui/inspector.rs | M | 4 |
| masks: add/edit shape, feather, invert, keyframes (MaskRenderer, setMaskKeyframeEasing) | partial: masks render (render/masks.rs) and can follow a track; no mask drawing/editing UI (no add_mask anywhere in app) | core masks.rs, ui/tracking.rs (follow only) | L (on-canvas editing) | 4 |
| blend modes | partial: renders (render/blend.rs, program.rs); no picker in Opacity section | ui/inspector.rs "Opacity" fold | S | 4 |
| clip.layout.* split screen (6), clip.pip.* (4 corners), clip.resetLayout | missing in UI | core `layouts.rs::apply_split_layout/apply_picture_in_picture/reset_layout`, no app caller | S-M (menu + submenu) | 4 |
| clip.freezeFrame | missing in UI | core `Clip::freeze` field only; app only draws it | S-M | 4 |
| Gaming effects (camera shake, RGB split, glitch, zoom punch, flash, VHS, radial blur, mirror, kaleidoscope, outline glow, lens distortion, posterize, invert, letterbox) | missing from picker; render code exists (render/effects.rs has gaming/VHS, VHS GPU on win-gpu-render) | render/effects.rs; branch win-gpu-render | S (ui) | 3 |
| Remove background / cutout effect | missing UI; cutout crate exists | Windows/cutout; branch windows-cutout | L | 3 |
| Rotoscope inspector: Subject cutout toggle, Any subject/People, edge feather (RotoscopeInspector) | MISSING (core effect kind exists in core/src/effects.rs; no UI, no segmentation analysis) | none | L (needs a model) | 3 |
| gaming and short-form effects (cameraShake, rgbSplit, glitch, zoomPunch, flash, vhs, radialBlur, mirror, kaleidoscope, outlineGlow, lensDistortion, posterize, invert, letterbox) | partial: core (`EFFECTS`) and renderer (render/effects.rs, GPU for flash/glitch/invert/kaleidoscope/letterbox/mirror/posterize, VHS on win-gpu-render) have them; the panel hard-codes the first 9 | editor.rs:562, ui/effects.rs LOOKS table; render/effects.rs; `win-gpu-render` (VHS) | S | 3 |
| removeBackground effect (BackgroundRemoval) / cutout | partial: `cutout` crate has mattes + compositing + a backend plug-in interface; no segmentation backend, no UI | Windows/cutout, render/effects.rs ("removeBackground") | L | 3 |
| blurFaces / autoReframe / autoCensor / VisionAnalysis / MouthAnalysis | missing (no face detection) | none | L | 3 |
| copyKeyframes / pasteKeyframes | missing | none | S | 3 |
| motionPath / setMotionPath / setSpatialInterpolation / setMotionPathTangent / moveMotionPathPoint / setMotionPathRoving | missing; not in core either (no spatial tangents, no roving) | none (grep "spatial" empty in core and app) | L | 3 |
| effects.preset.* (9 timed presets: hitShake, glitchHit, ...) | missing | none (`EffectPreset` not in Windows core; `win-looks-core` carries effects/title port, unmerged) | M | 3 |
| speed.ramp.* (4 presets) and speed.clearRamp | missing in UI | core `SpeedRampPreset`, `speed_ramp`; no app UI (`grep SpeedRamp app/src` empty) | S | 3 |
| Transition curves / gaming transitions | partial: 24 kinds present | core/transitions.rs | - | 2 |
| setTransitionEasing | partial: transition kind and length present; easing of the transition missing | ui/inspector.rs `transition_ui` | S | 2 |
| clip.stabilize / removeStabilization | partial: stabilise present, remove only maybe in panel | `Stabilize`, `ui/stabilize.rs` | S | 2 |
| clip.blurFaces | missing | none (no face detection) | L | 2 |
| clip.autoReframe | done: the Auto reframe card (follows the cutout when there is one, else what draws the eye; Calm; optional zoom with Scale keyframes; frame-shape buttons), core autoReframe(zoom:) compared in slots 59–60 | ui/reframe.rs, analysis/reframe.rs, core reframe.rs | – | – |
| Motion/animation via MotionOverlay handles keyframing | see motion overlay row (keyframe diamonds, graph, curves are PRESENT) | ui/keyframes.rs, value_graph.rs, curve_editor.rs | n/a | n/a |

### colour
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| setDynamicRange / declineHDRSuggestion / mediaColor / setToneMapping | done: Project settings' dynamic range with "Match HDR footage", the status bar's "This video is HDR" (Make project HDR / Keep SDR), the inspector's HDR section (recorded colour, tone mapping); both cores compared (setDynamicRange, setToneMapping, hdrState) | ui/hdr_prompt.rs, ui/inspector.rs, ui/project_settings.rs | – | – |
| color.auto | partial: auto in colour panel | `ui/color/mod.rs`, `scopes/analysis.rs` | S as action | 2 |
| color.resetGrade / clip.resetColor | partial: reset buttons in colour panel, no actions | `ui/color/*` | S | 2 |

### audio
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| Audio effect stack on clip (AudioEffectStack: EQ, compressor, etc., add/remove/toggle) | missing UI: DSP chain exists (media/audio_fx, applied in mix) and clipboard copies audio_effects, but nothing in inspector/mixer adds or edits them | media/audio_fx/mod.rs only | M | 4 |
| Transcript panel: speech-to-text on timeline/source, find & replace, correct word, select words then Lift/Delete/Insert/Overwrite/Mark In-Out, speakers, copy (TranscriptPanel, TranscriptDocument, TranscriptReader, TranscriptSpeakerOptions) | MISSING as text-based editing. Captions panel edits caption lines/times only. Core transcript.rs in progress | analysis/speech.rs, ui/captions.rs; branch win-core-edits (core transcript.rs) | L | 4 |
| audio effects stack on a clip (EQ, compressor, reverb, echo, denoise, de-ess, hum; setAudioEffectKeyframeEasing) | missing UI; engine present (media/audio_fx plays and exports them from clip.audio_effects); no card in inspector and no add/remove | media/audio_fx/mod.rs, repair.rs, dsp.rs; ui has none | M | 4 |
| enhanceVoice / learnNoiseProfile (VoiceEnhance, SpectralDenoise) | missing UI; denoise/de-ess/hum DSP exists in media/audio_fx/repair.rs | media/audio_fx/repair.rs | M | 4 |
| Sound moods + Enhance voice (denoise/de-ess/hum) | missing UI; repair.rs/dsp.rs exist | media/audio_fx/repair.rs | M | 3 |
| Auto duck sheet (dialogue / music to lower) | missing; no core module | none | M | 3 |
| Microphone picker (VoiceMicPicker) | MISSING: default input only | ui/voice_over.rs, media/windows/capture.rs | S | 3 |
| Transcript cleanup: remove filler words / shorten pauses (TranscriptCleanup) | MISSING (silence detection exists in detect.rs; no filler words) | ui/detect.rs (silence only); core transcript.rs on win-core-edits | M | 3 |
| autoDuck (Ducking.swift) | missing; not in core (silence.rs has no ducking) | none | M | 3 |
| audioStreams / setAudioStreamLayout / mergeAudioStreams / separateAudioStreams / fillAudioStreams | missing; probe reads streams (media/windows/probe.rs) but no model or UI | none | L | 3 |
| findSync / syncBySound | partial: analysis and core `sync_clips` present (multicam uses it); no "sync clips by sound" command on the timeline | analysis/sound_sync.rs, core audio_sync.rs, ui/multicam.rs | S | 3 |
| submixes: addSubmix / setSubmix* / setTrackOutput | missing; not in core (core/mixer.rs has no submix) | none | L | 3 |
| audio.normalizeClip / normalizeMix | partial: loudness in export and mixer, no one-click actions | `media/audio_fx/loudness.rs`, `ui/mixer.rs` | S-M | 3 |
| audio.enhanceVoice | missing (audio_fx module may carry pieces) | `media/audio_fx/mod.rs` only | M | 3 |
| Auto censor (accessibilityLabel in TranscriptPanel) | MISSING | none | M | 2 |
| addSoundMood / setSoundMood (SoundMoods, MoodDSP) | missing; not in core | none | M | 2 |
| remixMusic / remixTarget / remixRange (MusicRemix) | missing; not in core | none | L | 2 |
| sends: addSend / setSendLevel / setSendPreFader | missing; not in core | none | L | 2 |
| mix effects on a bus: addMixEffect / moveMixEffect / ...Keyframing | missing; not in core | none | L | 2 |
| audio.makeVoiceLevel | missing | none | M | 2 |
| Auto censor (bleep/mute words, mouth blur) | missing; no core, no UI | none | L | 1 |
| audio.mood.* | missing | none | M | 1 |
| audio.remix (Remix Music) | missing | none | L | 1 |
| audio.autoCensor / text.bleepMarkers | missing | none | M | 1 |

### titles-graphics
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| edit by transcript: deleteTranscriptRange(s) / liftTranscriptRange / removeFillers / searchTranscript | missing | `win-core-edits` core transcript.rs; no screen | M after core | 4 |
| Graphic templates browser (GraphicTemplateBrowser: search, accent/secondary colour, font, at playhead / to end, keep as one clip) | missing; core graphics.rs only on branch | branch win-core-edits (core graphics.rs) | L | 3 |
| Shape layers (GraphicControls) + style sheet (fill, gradient, outline, shadow, reveal) | missing; core in progress | branch win-core-edits (core only) | L | 3 |
| Captions: auto captions (language, track source, include muted), style presets grid, edit lines, import/export SRT/VTT | partial: all present except spoken-language/source-track choice, custom style editor, speaker names/colours (CaptionSpeakerPicker, iPad itself stubbed NEEDS ENGINE) | ui/captions.rs, analysis/captions.rs, ui/analysis_jobs.rs | S | 3 |
| Title style sheet: presets, shape, box colour, edges, uppercase, entrance/exit with frames, typing follows speech (TitleStyleSheet) | PARTIAL: animation in/out present; no style presets, shapes, edges, uppercase, speech-follow | ui/titles.rs (animation grid line 156) | M | 3 |
| Template sample / graphic template gallery thumbnails (TemplateSample, GraphicTemplateBrowser) | MISSING. core graphics.rs only on branch | none; branch win-core-edits (core only) | M | 3 |
| graphicTemplates / searchTemplates / templatePreview / addTemplate / addGraphic | missing | core `graphics.rs` only on `win-core-edits`; no screen | M after core | 3 |
| setSelectedGraphic / setShapeParameter / shape keyframing (rectangles, circles, lines) | missing | `win-core-edits` core graphics.rs; no screen | M after core | 3 |
| generateCaptions / restyleCaptions / setSelectedTitleLook / cancelCaptions / captionLanguages | partial: auto captions heard offline by Whisper large-v3-turbo (analysis/whisper, optional download; language heard from the sound) or else Windows speech (SAPI), look presets, edit lines, import/export subtitle files; no language picker yet | ui/captions.rs, analysis/captions.rs, analysis/whisper/, analysis/windows/sapi.rs | S (language picker) | 3 |
| transcript: transcribe / transcribeTimeline / correctTranscriptWord / renameSpeaker | missing (captions come from speech; no transcript object) | `win-core-edits` core transcript.rs (549 lines); app speech in analysis/speech.rs | L | 3 |
| transcript.transcribe / removeFillers (text-based editing) | missing | core `transcript.rs` in `claude/win-core-edits` (unmerged); `analysis/speech.rs` exists | L | 3 |
| Title style sheet presets (TitleStyleSheet is slice later) / Creator designs and presets: YouTube subscribe, Twitch follow, Like, Chapter intro, Live alert (CreatorDesign/Preview/Settings) | missing | none | M | 2 |
| Transcript-based editing (not in A-L but core transcript) | missing; core only on branch | branch win-core-edits | L | 2 |
| animated stills (StillAnimation, AnimatedImages: GIF / animated media) | missing | core still.rs on `win-core-edits` only | M | 2 |
| translateCaptions (CaptionTranslation) | missing (no translation anywhere) | none | L | 2 |
| captionsFromTranscript / resegmentCaptions / setCaptionSpeaker | missing (no speaker or resegment) | none | M | 2 |
| text.captionsFromTranscript, text.captionMode (recut) | missing | none; core `transcript.rs` in `claude/win-core-edits` (unmerged, no UI) | M | 2 |
| graphics (shape templates) | missing | core `graphics.rs` in `claude/win-core-edits` (unmerged) | L | 2 |
| captionBleepRanges / addBleepMarkers (profanity bleeps) | missing | none | M | 1 |

### export
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| Still export: frame/range stills, interval, contact sheet, format/size, share (StillExportScreen) | MISSING (core still_export.rs exists; no UI, no "Export frame" command found) | core/src/still_export.rs; ui: none | M | 4 |
| exportStill / exportFrames / saveImagesToPhotos | missing UI; core-only (core still_export.rs: StillExportSettings, FrameSequenceSettings) | core/src/still_export.rs; app none | M | 4 |
| Burn in captions / embed switchable subtitles / embed chapter markers | missing in dialog (core export_settings has chapters; no soft-subtitle muxing; no burn-in toggle) | core/export_settings.rs | M | 3 |
| Still image export (StillExportScreen is S slice) and Animated image export (AnimatedExportScreen: GIF/APNG, width, fps, loop, dither, colour quality, estimated size) | missing UI; core/still_export.rs exists, no app use | core/still_export.rs | M | 3 |
| Archive export (ArchiveExportSheet: pack project+media, handle omitted media, share) / Open archive inbox (ArchiveInbox, iCloud) | missing UI; core archive/project_archive.rs + zip exist | core/archive | M | 3 |
| Timeline exchange (EditorExchangeSheet: FCPXML/EDL out) | partial: import of FCPXML/Premiere/EDL present; export of timeline missing | ui/project_import.rs, core/import | M | 3 |
| exportSubtitles / subtitleText / canEmbedSubtitles | partial: sidecar subtitle export present (File > Export subtitles); no soft-embed into the video file | ui/captions.rs, core subtitles.rs; no `SoftSubtitles` port | M | 3 |
| youTubeChapters / canEmbedChapters (Chapters.swift) | missing; not in core (only mentioned in export_settings.rs) | none | S for text export + core port | 3 |
| queueExport / ExportQueueRunner / platformWarnings / safeZones / safeZoneWarnings | missing; none in core (ExportQueue, PlatformPresets, SafeZones not ported) | none | L | 3 |
| exportForOtherEditor (FCPXML / XMEML / EDL out; ExchangeExport, ExchangePackage) | missing; Windows imports only (core/import/*), no exporters | core/src/import/ only | L | 3 |
| file.exportFCPXML / PremiereXML / EDL (export to other editors) | missing (import only) | importers in core `import/{fcpxml,xmeml,edl}.rs`; no writer | M-L | 3 |
| YouTube chapters / video description text export | missing; chapters data in core only | core/export_settings.rs | S | 2 |
| Render settings: Render In to Out/all, render when idle, cache limit, cache usage, delete files (RenderSettings) | PARTIAL: Render in to out / all / delete in Sequence menu. Missing cache limit, idle rendering toggle, size readout | ui/render_cache_ui.rs, ui/menu.rs | S | 2 |
| exportAnimated / animatedExportEstimate (GIF / APNG) | missing UI; settings in core (AnimatedExportSettings); no encoder in app | core/src/still_export.rs | M | 2 |
| export size target (ExportSizeTarget, "fit to N MB") | missing; not in core | none | M | 2 |

### project-files
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| Project versions: save version, automatic versions, restore/restore as copy, rename, delete (ProjectVersions) | MISSING (core archive/versions.rs exists; no UI; no snapshot) | core/src/archive/versions.rs; ui: none | M | 4 |
| exportArchive / importArchive (ProjectArchiver, MediaTrimmer, collect media) | missing UI; core-only (core/archive/project_archive.rs, zip.rs; no app code uses editor_core::archive) | core/src/archive/ | M | 4 |
| New project sheet: name, shape, resolution 1080p/4K, frame rate, match first clip, fit for new clips (NewProjectView) | PARTIAL: New project exists with canvas/size/frame rate; no match-first-video, fit-for-new-clips (editor.rs has a match-first term; not in the form) | ui/projects.rs | S | 3 |
| Project recovery card: recover damaged/repaired project (ProjectRecoveryCard) | MISSING | none | S | 3 |
| Export archive / import archive of a project (ProjectsView "Export archive", ArchiveExport sheets are slice A) | MISSING UI (core archive/project_archive.rs, zip.rs exist) | core/src/archive; ui: none | M | 3 |
| saveVersion / restoreVersion / deleteVersion / renameVersion (VersionKeeper) | missing UI; core-only (core/archive/versions.rs) | core/src/archive/versions.rs | M | 3 |
| ProjectRecovery (crash recovery) | missing | none | M | 3 |
| Recovery / versions | missing UI; core archive/versions.rs | core/archive/versions.rs | M | 2 |
| Project settings sheet incl. "Add audio as merged/separate tracks" (ProjectSettingsSheet) | PARTIAL: canvas + frame rate present; audio-as option missing | ui/projects.rs settings_window | S | 2 |
| Nearby transfer: send/receive project over local network (NearbySheet) | MISSING; no desktop equivalent needed (files can be copied). Could be replaced by archive export | none | L | 1 |
| cloud archives / NearbyTransfer / Transfer (CryptoKit, AirDrop-like) | missing; not applicable or L (Windows has no equivalent link) | none | L | 1 |

### interface-gestures
| iPad feature | Windows state | Where | Size | Impact |
|---|---|---|---|---|
| Command palette (view.commandPalette, Cmd+Shift+P, search all actions, argument input for parameter actions, category filter) | missing | none | M (egui window over a catalogue list; needs one action list the app can search) | 4 |
| Drag between panels | missing for panels; effects->clip via click only (no drag of effect onto a clip); media bin->timeline drag present | media_bin.rs | S (drag effect to clip) | 3 |
| Panel workspace: float / move / swap / insert panels, restore layout, panel menu (PanelWorkspace, PanelDrag, PanelLayout, PanelArrangement, WorkspaceTab) | PARTIAL: fixed layout with draggable splitters, panels show/hide, sizes remembered. No dock/undock, drag-between-panels, floating, swap, restore-layout command (the docking branch does not exist) | ui/layout.rs, ui/editor_screen.rs | L | 3 |
| Action catalogue shared by app (ids, titles, categories, symbols) | partial: ported in core, unused by app | core `key_shortcuts.rs` (stale); app `ui/shortcuts.rs` has separate 87-variant enum | M (retarget `shortcuts.rs` to catalogue ids, keep Premiere keys as defaults) | 3 |
| Clip edit menu / right-click commands (ClipEditMenu) | partial: right-click menu exists, fewer commands | `ui/timeline/mod.rs::menu_ui` (~line 700: transition, group/ungroup (win-screens, merged), nest, copy/paste) ; no attributes, layout, speed ramp entries | S | 3 |
| Dark-only, accessibility labels | dark theme present; widgets carry widget_info labels | ui/theme.rs | - | 2 |

## Closed since this list was written (branch claude/win-parity)
- Effects panel offers 23 effects (all but Remove background).
- Blend mode picker in Effect Controls > Opacity.
- Speed ramp presets, Clear ramp, slow-motion quality and Freeze frame (2 s) in Effect Controls > Speed.
- Readout by the pointer (edge timecode and signed delta) while trimming, rolling or slipping.
- Lift (;), Extract (') and Mark clip (X) in the Sequence menu and keymap. Insert / Overwrite still need a source monitor.
- Marquee select was already in main (box drag on empty lane); the table above was wrong on that row.

## Premiere menu audit (Edit, Clip, Sequence, Markers, Graphics, timeline right-click)

Present before this audit: Undo/Redo, Cut/Copy/Paste, Paste/Remove attributes, Delete, Ripple delete, Select all,
Deselect, Duplicate, Split, Add edit to all tracks, Ripple trim previous/next, Speed/Duration, Reverse, Freeze, Link/Unlink,
Group/Ungroup, Nest, Multicam, Replace clip, Insert/Overwrite, Lift/Extract, Match frame, Render in to out/all/delete,
Add tracks, Delete track, Snap, Zoom, Mark in/out/clip, Go to in/out, Clear in/out, Add/delete marker, Next/previous
marker, Subclips (bin), Fit modes, transitions (video, audio, default), Titles, Graphics shapes, Auto reframe.

Added in this pass: Crop effect (both cores, CPU and card renderers), Paste insert (Ctrl+Shift+V), Clear all markers
(Ctrl+Alt+M), Mark selection (/), Go to next/previous gap (Shift+' / Shift+;), Extend selected edit to playhead (E),
Graphics arrange (bring to front / forward, send backward / to back) in the graphic inspector.

Still missing (need a model field or are not meant for Windows):
| Item | Why not done |
|---|---|
| Enable / disable clip (Shift+E) | needs a `Clip.enabled` field in both cores, and the iPad renderer and mixer to skip it |
| Rename clip, clip label colours | need a clip name / label field in both cores (the iPad draws names from the media) |
| Reverse match frame | needs the Source monitor to show the timeline's frame back in its media; not built |
| Render selection | the render cache renders a range or all; no selection range |
| Normalize master track, Edit in Audition, Adobe-only items | not applicable |
| Chapter and flash-cue marker types | chapters exist as export chapters, not as a marker kind |

## Fresh gap audit (Dec 16, 2026): iPad `App/Sources/UI` + `Engine` and `docs/` against the Windows app
Checked each iPad screen and `EditorModel+*` against `Windows/app/src/ui` and `Windows/core`. Most of the earlier top 15
is closed (see the appendix above). What is still missing on Windows:

| # | Feature | Where on the iPad | Windows state | Size |
|---|---|---|---|---|
| 1 | Fit music to length (remix) | `EditorModel+Remix.swift` | done: Remix music screen | - |
| 2 | Copy and paste keyframes | `KeyframeGraphSheet`, `EditorModel+KeyframeGraph` | core has it (`copy_keyframes`); no buttons | S |
| 4 | Motion path and spatial keyframes on the preview | `MotionPathTools`, `MotionOverlay` | core has it (`set_motion_path`…); no preview handles | M |
| 5 | Find highlights in long recordings | `EditorModel+Highlights` | core has the scoring (`highlights.rs`); no analysis job or screen | L |
| 6 | HDR: per-clip tone mapping, project dynamic range suggestion | `EditorModel+HDR` | core `hdr.rs`; only the project setting is shown | M |
| 7 | Caption translation | `CaptionTranslation.swift` | needs a translation source: the iPad uses Apple's on-device Translation; Windows has no offline translator in the app, and a cloud service would send the owner's captions out, so it waits for the owner to choose one (a downloadable open model such as Opus-MT / NLLB needs the same licence check as the face models) | L |
| 8 | Speaker labels: picker, review, per-speaker caption styles | `CaptionSpeakerPicker`, `TranscriptSpeakerReview` | done: per-line picker (win-screens), per-speaker colour and height and previous / next line buttons (Captions → Speakers); names (kept in the transcripts as the iPad does, written into WebVTT as voices) and play-first-line done | - |
| 9 | Shot review: audition a whole recording beyond the clip's trims | `ShotReview.swift` | done: Clip → Source shots… (scan, choose, subclips in a new bin) | - |
| 10 | Title and graphic style presets (save, apply) | `TitleStyleSheet`, `GraphicStyleSheet` | missing; only "My styles" for captions | M |
| 11 | Face-aware facecam layouts | `EditorModel+Layouts` (faces) | done: Clip → Facecam… (corner and split); the face box is a guess from picture detail plus sliders, no face detector yet | M (a detector) |
| 12 | Preview quality indicator (automatic quality and why) | `PerformanceMonitor.swift` | missing; manual quality only | S |
| 13 | Sound review of the timeline (silence and sync suggestions on a screen) | `TimelineSoundReview` | silences and duck exist as dialogs; no combined review | M |
| n/a | Photo gallery, Nearby (AirDrop), gallery transfer, haptics | `PhotoBrowser`, `NearbySheet`, `GalleryTransfer` | not applicable on a desktop (files and the clipboard cover it) | - |

Built from this audit (Dec 16): #1 Fit music to length (done on main as the Remix music screen), #2 copy and paste keyframes (a value's graph), and the
core of #4: "Smooth motion path" and the path point kind in Motion (the preview already draws along the path; dragging the
path's points and tangents on the preview is still missing, M).

Subtitles (Dec 16): File → Export subtitles… now has the iPad's choices (track, SRT / WebVTT / plain transcript, keep styling,
speaker names as voices, whole timeline or in to out); Import SRT / VTT can start the file later or earlier on the timeline;
a test checks that the captions burned into the export are the track's own clips and match the subtitle cues (and that
"Captions off" hides them). Still missing: "Embed switchable subtitles" (a text track inside the MP4 or MOV; the core has the
sample writer in `subtitles::timed_text`, the Windows writer has no text track), and "Embed marker chapters" (M each).

Embedded text tracks (Dec 16): the Export window has "In the file": Switchable subtitles (the top captions track as a tx3g
`sbtl` track) and Chapters from markers (a tx3g chapter track the picture points at with `tref/chap`), for MP4 and MOV. They
are added to the finished file (`export/mp4_text.rs`: new `trak` boxes in `moov`, the samples in a new `mdat` at the end,
old chunk offsets moved when `moov` comes first), so the encoder is untouched. Tests write synthetic MP4 files (moov last and
first), read the tracks back through the box tables and check the cues, chapters, the picture's bytes and the chapter
reference. Not yet tried: a real export played in Windows Media Player, VLC, QuickTime and an iPhone; the subtitle track
has no style (white text at the bottom), the name is "Subtitles" and the language "und".
