import EditorCore
import SwiftUI

struct EditorEffects: View {
    @ObservedObject var model: EditorModel
    let controls: Bool
    let paired: Bool
    let revealControls: () -> Void
    @Environment(\.inspectorTool) private var sharedTool
    @State private var localTool: InspectorTool?
    private var tool: Binding<InspectorTool?> { sharedTool ?? $localTool }
    private var colourBinding: Binding<Bool> {
        Binding(get: { tool.wrappedValue == .colour }, set: { tool.wrappedValue = $0 ? .colour : nil })
    }
    @State private var cut: TransitionCut?
    @State private var activeAdjustment: String?
    @State private var editTitle = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 7) {
                if let clip = model.selectedClip, let location = model.project.locate(clip.id) {
                    let track = model.project.tracks[location.track]
                    if controls || track.kind == .audio {
                        let words = clip.title?.text ?? ""
                        let name = model.project.mediaItem(clip.mediaID)?.name ?? "Clip"
                        Text(words.isEmpty ? name : words)
                            .font(.footnote.weight(.semibold)).lineLimit(1)
                    }
                    if controls, model.selectedClipIsHDR {
                        Picker("HDR to SDR", selection: Binding(
                            get: { clip.toneMapping },
                            set: { model.setToneMapping($0, for: clip.id) }
                        )) {
                            ForEach(HDRToneMapping.allCases) { Text($0.title).tag($0) }
                        }
                        .frame(minHeight: 44)
                        .disabled(track.locked)
                    }
                    effectPanels(clip, on: track)
                    if controls, clip.title != nil, !track.locked {
                        Button {
                            finishAdjustment()
                            model.player.pause()
                            editTitle = true
                        } label: {
                            Label("Edit title", systemImage: "textformat")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(StudioButton())
                    }
                    if track.locked {
                        Text("Unlock the track to change this clip.")
                    } else if let item = model.project.mediaItem(clip.mediaID) {
                        if !(paired && controls) && model.canHaveTransition(clip.id) {
                            StudioHeading("Transitions")
                            Button {
                                model.player.pause()
                                cut = TransitionCut(id: clip.id)
                            } label: {
                                Label("Incoming transition", systemImage: "arrow.left.arrow.right")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(StudioButton())
                        }
                        if controls {
                            if let title = clip.title {
                                if let graphic = clip.graphic, !graphic.shapes.isEmpty {
                                    GraphicControls(model: model, clip: clip, graphic: graphic)
                                        .id(clip.id)
                                }
                                TitleStyleButton(model: model, clipID: clip.id, title: title)
                            }
                            InspectorTools(video: track.kind == .video,
                                           hasSound: model.soundClip(of: clip.id) != nil, selection: tool)
                            detail(clip, item: item, track: track)
                            clipControls(clip, track: track, $showColour: colourBinding)
                        } else if track.kind == .video {
                            Text("Colour presets").textCase(.uppercase).font(.caption2.bold()).tracking(1.2).foregroundStyle(.secondary)
                            colourPreset("Monochrome", ColorAdjustment(contrast: 1.12, saturation: 0))
                            colourPreset("Vivid", ColorAdjustment(contrast: 1.12, saturation: 1.3))
                            colourPreset("Golden hour", ColorAdjustment(exposure: 0.15, saturation: 1.1, temperature: 0.45))
                            colourPreset("Cool dusk", ColorAdjustment(exposure: -0.3, contrast: 1.08, temperature: -0.4))
                            Divider()
                            Button {
                                tool.wrappedValue = .motion
                                revealControls()
                            } label: {
                                Label("Motion", systemImage: "move.3d")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(StudioButton())
                            .accessibilityLabel("Open motion controls")
                        } else {
                            preset("Half volume") { $0.volume = 0.5 }
                            preset("Full volume") { $0.volume = 1 }
                        }
                    }
                    if controls && (track.locked || tool.wrappedValue == .timing) {
                        Divider()
                        let rate = model.project.settings.frameRate
                        LabeledContent("Start", value: rate.timecode(clip.start))
                        LabeledContent("End", value: rate.timecode(clip.end))
                        LabeledContent("Duration", value: rate.timecode(clip.duration))
                    }
                } else {
                    Text("Select a clip on the timeline first.").foregroundStyle(Studio.muted)
                    if !controls {
                        EffectBrowser(model: model, clip: nil, revealControls: revealControls)
                    }
                }
            }
            .font(.footnote.monospacedDigit())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .sheet(item: $cut) { cut in
            CutPicker(model: model, clipID: cut.id)
        }
        .onChange(of: model.selection) { _, _ in localTool = nil }
        .onChange(of: tool.wrappedValue) { _, _ in finishAdjustment() }
        .onDisappear { finishAdjustment() }
        .onChange(of: controls) { _, _ in finishAdjustment() }
        .sheet(isPresented: $editTitle) {
            if let clip = model.selectedClip, let title = clip.title {
                TitleInspector(model: model, clipID: clip.id, content: title)
            }
        }
    }

    @ViewBuilder
    private func clipControls(_ clip: Clip, track: Track, @Binding showColour: Bool) -> some View {
        if track.kind == .video {
            ColourGrading(model: model, clip: clip)
                .id(clip.id)
            DisclosureGroup(isExpanded: $showColour) {
                colourSlider("Exposure", \.exposure, -3...3)
                colourSlider("Contrast", \.contrast, 0...2)
                colourSlider("Saturation", \.saturation, 0...2)
                colourSlider("Temperature", \.temperature, -1...1)
                colourSlider("Tint", \.tint, -1...1)
                Button {
                    model.adjustSelection("Colour") { $0.color = .identity }
                } label: {
                    Text("Reset all colour").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(StudioButton())
                .disabled(clip.color.isIdentity)
            } label: {
                Label("Colour", systemImage: "slider.horizontal.3")
                    .font(.footnote.weight(.semibold)).frame(minHeight: 44)
            }
        }
    }

    @ViewBuilder
    private func detail(_ clip: Clip, item: MediaItem, track: Track) -> some View {
        if tool.wrappedValue == .motion {
            motion(clip, item: item, track: track)
        }
        if tool.wrappedValue == .masks && track.kind == .video {
            MaskControls(model: model, clip: clip)
        }
        if tool.wrappedValue == .fades {
            fadeSlider(clip, incoming: true)
            fadeSlider(clip, incoming: false)
        }
        if tool.wrappedValue == .clip {
            clipActions(clip)
        }
        if tool.wrappedValue == .timing && !item.hasNoLength {
            Menu {
                ForEach([0.05, 0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 4, 8, 12, 16, 20], id: \.self) { speed in
                    Button("\(speed.formatted())×") { model.setSpeed(speed) }
                }
            } label: {
                LabeledContent("Speed", value: "\(clip.speed.formatted())×")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(item.kind == .title)
            .accessibilityLabel("Clip speed")
            .accessibilityValue("\(clip.speed.formatted()) times")
        }

        if tool.wrappedValue == .audio, let sound = model.soundClip(of: clip.id), let location = model.project.locate(sound.id) {
            let soundTrack = model.project.tracks[location.track]
            if sound.id != clip.id {
                Label("Audio · \(soundTrack.name)", systemImage: "link").font(.headline)
                fadeSlider(sound, incoming: true).disabled(soundTrack.locked)
                fadeSlider(sound, incoming: false).disabled(soundTrack.locked)
            }
            BeatControls(model: model, sound: sound, progress: model.audioAnalysis)
                .id(sound.id)
                .disabled(soundTrack.locked)
            Toggle("Mute clip", isOn: Binding(
                get: { sound.muted },
                set: { muted in
                    model.edit("Mute clip") { try $0.adjust(sound.id) { $0.muted = muted } }
                }
            ))
            .frame(minHeight: 44)
            .disabled(soundTrack.locked)
            adjustment("Volume", .volume, 0...4, percent: true)
                .disabled(sound.muted || soundTrack.locked)
            AudioEffectStack(model: model, clip: sound)
                .id("effects-\(sound.id)")
                .disabled(soundTrack.locked)
            if track.kind == .video {
                action("Detach audio", id: clip.id, detach: true)
                    .disabled(soundTrack.locked || (clip.muted && sound.id == clip.id))
            }
        }
    }

    @ViewBuilder
    private func motion(_ clip: Clip, item: MediaItem, track: Track) -> some View {
        if track.kind == .video {
            StudioHeading("Motion")
            if item.kind == .video || item.kind == .image {
                PictureFitMenu(title: "Clip fit", fit: clip.transform.fit, select: model.setFit)
            }
            MotionPreviewLink(model: model, player: model.player, clip: clip)
            adjustment("Scale", .scale, 0.01...4, percent: true)
            adjustment("Horizontal position", .x, -1...1, percent: true)
            adjustment("Vertical position", .y, -1...1, percent: true)
            adjustment("Rotation", .rotation, -180...180)
            adjustment("Opacity", .opacity, 0...1, percent: true)
            Button {
                model.player.pause()
                if !clip.range.contains(model.player.time) { model.editorSeek(clip.start) }
                ClipValues.apply([.scale: 1, .x: 0, .y: 0, .rotation: 0, .opacity: 1],
                                 to: clip.id, at: model.player.time, name: "Reset motion", model: model)
            } label: {
                Text("Reset motion").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(StudioButton())
        }
    }

    @ViewBuilder
    private func clipActions(_ clip: Clip) -> some View {
        ClipLinkAction(model: model, clip: clip, compact: false).buttonStyle(.bordered)
        SceneDetectionButton(model: model, clip: clip)
        action("Duplicate clip", id: clip.id, detach: false)
        ClipAttributesMenu(model: model)
    }

    private func colourSlider(_ name: String, _ path: WritableKeyPath<ColorAdjustment, Double>,
                              _ limits: ClosedRange<Double>) -> some View {
        let normal = ColorAdjustment.identity[keyPath: path]
        let value = Binding<Double>(
            get: { model.selectedClip?.color[keyPath: path] ?? normal },
            set: { value in model.adjustSelection("Colour") { $0.color[keyPath: path] = value } }
        )
        let reading = value.wrappedValue.formatted(.number.precision(.fractionLength(2)))
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(name)
                Spacer(minLength: 0)
                Text(reading).foregroundStyle(Studio.sky)
                Button {
                    value.wrappedValue = normal
                } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Reset \(name)")
                .disabled(value.wrappedValue == normal)
            }
            Slider(value: value, in: limits, step: 0.01) { editing in
                if editing {
                    activeAdjustment = "Colour"
                    model.beginDrag()
                } else {
                    finishAdjustment()
                }
            }
            .frame(minHeight: 44)
            .accessibilityLabel(name)
            .accessibilityValue(reading)
        }
    }

    private func fadeSlider(_ clip: Clip, incoming: Bool) -> some View {
        let rate = model.project.settings.frameRate
        let name = model.selection == clip.id ? (incoming ? "Fade in" : "Fade out")
                                              : (incoming ? "Audio fade in" : "Audio fade out")
        let duration = incoming ? clip.fadeIn : clip.fadeOut
        let available = clip.duration - (incoming ? clip.fadeOut : clip.fadeIn)
        let frames = rate.frameIndex(at: available)
        let value = Binding<Double>(
            get: { Double(rate.frameIndex(at: duration)) },
            set: { frame in
                guard let id = model.selection, id == clip.id || model.soundClip(of: id)?.id == clip.id else { return }
                let length = rate.time(ofFrame: Int64(frame))
                model.edit("Fade") { project in
                    try project.adjust(clip.id) {
                        if incoming { $0.fadeIn = length } else { $0.fadeOut = length }
                    }
                }
            }
        )
        return VStack(spacing: 0) {
            LabeledContent(name, value: rate.timecode(duration))
            Slider(value: value, in: 0...Double(max(1, frames)), step: 1) { editing in
                if editing {
                    activeAdjustment = "Fade"
                    model.beginDrag()
                } else {
                    finishAdjustment()
                }
            }
            .disabled(frames == 0)
            .frame(minHeight: 44)
            .accessibilityLabel(name)
            .accessibilityValue(rate.timecode(duration))
        }
    }

    private func action(_ name: String, id: UUID, detach: Bool) -> some View {
        Button {
            var result: Clip?
            let changed = model.edit(name) { project in
                result = detach ? try project.detachAudio(id) : try project.duplicate(id)
            }
            if changed, let result {
                model.selection = result.id
                model.editorSeek(result.start)
            } else {
                model.message = "This clip could not be changed."
            }
        } label: {
            Text(name).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(StudioButton())
    }

    private func finishAdjustment() {
        guard let name = activeAdjustment else { return }
        activeAdjustment = nil
        model.endDrag(name)
    }

    private func colourPreset(_ name: String, _ basic: ColorAdjustment) -> some View {
        preset(name) { clip in
            var colour = basic
            colour.lut = clip.color.lut
            colour.grade = clip.color.grade
            clip.color = colour
        }
    }

    private func preset(_ name: String, change: @escaping (inout Clip) -> Void) -> some View {
        Button {
            model.adjustSelection(name, change)
            if let clip = model.selectedClip, let location = model.project.locate(clip.id) {
                tool.wrappedValue = model.project.tracks[location.track].kind == .audio ? .audio : .colour
            }
            revealControls()
        } label: {
            Text(name).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(StudioButton())
    }

    @ViewBuilder
    private func adjustment(_ name: String, _ property: ClipProperty,
                            _ limits: ClosedRange<Double>, percent: Bool = false) -> some View {
        if let selection = model.selectedClip,
           let clip = property == .volume ? model.soundClip(of: selection.id) : selection {
            ClipAdjustment(model: model, player: model.player, clip: clip, property: property,
                           name: name, limits: limits, percent: percent) { editing in
                if editing {
                    model.player.pause()
                    activeAdjustment = name
                    model.beginDrag()
                } else {
                    finishAdjustment()
                }
            }
        }
    }

    @ViewBuilder
    private func effectPanels(_ clip: Clip, on track: Track) -> some View {
        if !track.locked, track.kind == .video {
            if controls {
                EffectStack(model: model, clip: clip)
            } else {
                EffectBrowser(model: model, clip: clip, revealControls: revealControls)
            }
            CreativeLookControl(model: model, clip: clip, controls: controls, revealControls: revealControls)
                .id(clip.id)
        }
    }
}
