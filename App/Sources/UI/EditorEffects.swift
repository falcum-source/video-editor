import EditorCore
import SwiftUI

struct EditorEffects: View {
    @ObservedObject var model: EditorModel
    let controls: Bool
    let paired: Bool
    let revealControls: () -> Void
    @Environment(\.inspectorTool) private var sharedTool
    @Environment(\.workspaceColourVisible) private var colourVisible
    @State private var localTool: InspectorTool?
    @State private var linkedTool: InspectorTool?
    @FocusState private var editingNumber: ClipProperty?
    private var tool: Binding<InspectorTool?> { sharedTool ?? $localTool }
    private var colourBinding: Binding<Bool> {
        Binding(get: { tool.wrappedValue == .colour }, set: { tool.wrappedValue = $0 ? .colour : nil })
    }
    @State private var cut: TransitionCut?
    @State private var editTitle = false
    @State private var browser = EffectBrowserState()

    var body: some View {
        let group = model.selectedPictures
        GeometryReader { panel in
            ScrollViewReader { reader in
                inspector(inset: controls ? InspectorSizing.inset(width: panel.size.width) : 10,
                          reader: reader, size: panel.size, group: group)
            }
            // Combined mobile tabs reuse this view, but their offsets belong
            // to different lists. Keep independent split panels mounted.
            .id(controls)
            .modifier(EffectDropTarget(model: model, controls: controls, group: group))
        }
    }

    private func inspector(inset: CGFloat, reader: ScrollViewProxy, size: CGSize, group: EffectSelection?) -> some View {
        let available = max(0, size.width - 2 * inset)
        func reveal(_ property: ClipProperty) {
            // Show both 44 pt rows when possible. Give the input priority otherwise.
            reader.scrollTo(property, anchor: size.height < 88 ? .top : nil)
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: controls ? 4 : 7) {
                if let group {
                    VStack(alignment: .leading, spacing: 4) {
                        if controls { sharedControls(group) }
                        SharedEffectPanel(model: model, group: group, controls: controls, reader: reader, viewport: size.height,
                                          width: available, browser: $browser, revealControls: revealControls)
                    }
                    .id(group.clips.map(\.id))
                    .id(group.chosen)
                }
                if group == nil || controls {
                    if let clip = model.selectedClip, let location = model.project.locate(clip.id) {
                        let track = model.project.tracks[location.track]
                        if track.kind == .video && track.hidden {
                            Text("Show this track to change the clip.").foregroundStyle(Studio.muted)
                        } else {
                            clipInspector(clip, track: track, reader: reader, size: size, available: available, shared: group != nil)
                        }
                    } else if group == nil {
                        if controls {
                            Text("Select a clip on the timeline first.").foregroundStyle(Studio.muted)
                        } else {
                            EffectBrowser(model: model, state: $browser, width: available, clip: nil, revealControls: revealControls)
                        }
                    }
                }
            }
            .font(.footnote.monospacedDigit())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, inset)
            .padding(.vertical, controls ? 6 : 10)
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier(controls ? "editor.clipInspector" : "editor.effectBrowser")
        .preference(key: ProjectInputActive.self, value: editingNumber != nil)
        .onChange(of: tool.wrappedValue, initial: true) { _, next in
            // Fit and analysis controls can push Scale out of view.
            if controls, group == nil, next == .motion { reveal(.scale) }
        }
        .onChange(of: editingNumber) { _, field in
            // Switching fields can leave the keyboard at exactly the same height.
            if let field { reveal(field) }
        }
        .onChange(of: size.height) { previous, height in
            // A keyboard leaves less room than the original scroll viewport.
            // Don't fight interactive dismissal as the panel grows again.
            if let editingNumber, height < previous { reveal(editingNumber) }
        }
        .sheet(item: $cut) { cut in
            CutPicker(model: model, clipID: cut.id)
        }
        .onChange(of: model.selection) { _, _ in localTool = nil }
        .sheet(isPresented: $editTitle) {
            if let clip = model.selectedClip, let title = clip.title {
                TitleInspector(model: model, clipID: clip.id, content: title)
            }
        }
    }

    @ViewBuilder
    private func sharedControls(_ group: EffectSelection) -> some View {
        let clip = group.clips[0]
        if group.primary == clip.id, let location = model.project.locate(clip.id),
           let item = model.project.mediaItem(clip.mediaID) {
            let track = model.project.tracks[location.track]
            let name = clip.name ?? item.name
            SharedClipControls(model: model, group: group, primaryName: track.locked || track.hidden ? nil : name, tool: tool) {
                detail(clip, item: item, track: track)
            }
        } else {
            // The last tapped clip was audio. Keep its own Fades panel separate.
            SharedClipControls(model: model, group: group, primaryName: nil, tool: $linkedTool) { EmptyView() }
        }
    }

    @ViewBuilder
    private func clipInspector(_ clip: Clip, track: Track, reader: ScrollViewProxy, size: CGSize, available: CGFloat, shared: Bool) -> some View {
        if controls || track.kind == .audio {
            let words = clip.title?.text ?? ""
            let name = model.project.mediaItem(clip.mediaID)?.name ?? "Clip"
            let heading = clip.name ?? (words.isEmpty ? name : words)
            if shared {
                Text("This clip only").font(.caption2.weight(.semibold)).foregroundStyle(Studio.muted)
                    .accessibilityAddTraits(.isHeader).padding(.top, 6)
            }
            Text(heading)
                .font(.caption.weight(.semibold)).lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .background { WorkspaceStrip() }
                .accessibilityAddTraits(.isHeader)
        }
        if controls, model.selectedClipIsHDR {
            Picker("HDR to SDR", selection: Binding(
                get: { clip.toneMapping ?? .automatic },
                set: { model.setToneMapping($0, for: clip.id) }
            )) {
                ForEach(HDRToneMapping.allCases) { Text($0.title).tag($0) }
            }
            .frame(minHeight: 44)
            .disabled(track.locked)
        }
        if !shared {
            effectPanels(clip, on: track, reader: reader, viewport: size.height, width: available)
        } else if controls, track.kind == .video, !track.locked {
            CreativeLookControl(model: model, clip: clip, controls: true, revealControls: revealControls)
                .id(clip.id)
        }
        if controls, clip.title != nil, !track.locked {
            Button {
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
        } else if controls || track.kind == .audio || browser.search == nil,
                  let item = model.project.mediaItem(clip.mediaID) {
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
                let sharedVideo = shared && track.kind == .video
                InspectorTools(video: track.kind == .video,
                               hasSound: model.soundClip(of: clip.id) != nil, selection: tool,
                               section: sharedVideo ? .individual : .all)
                if !sharedVideo || (tool.wrappedValue != .motion && tool.wrappedValue != .fades) {
                    detail(clip, item: item, track: track)
                }
                if track.kind == .video {
                    if colourVisible {
                        Button { tool.wrappedValue = .colour } label: {
                            Label("Show colour controls", systemImage: "circle.hexagongrid")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .disabled(model.isDragging)
                        .accessibilityHint("Shows grading and basic correction in the Colour panel.")
                    } else {
                        ClipColourControls(model: model, clip: clip, showColour: colourBinding)
                    }
                }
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
            ClipTimingControls(model: model, clip: clip, video: track.kind == .video && item.kind == .video)
                .id(clip.id)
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
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 6)
                    .background { WorkspaceStrip() }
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
        ClipAppearanceControls(model: model, clip: clip).id(clip.id)
        ClipLinkAction(model: model, clip: clip, compact: false).buttonStyle(.bordered)
        SceneDetectionButton(model: model, clip: clip)
        action("Duplicate clip", id: clip.id, detach: false)
        ClipAttributesMenu(model: model)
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
            InspectorSlider(model: model, label: name, reading: rate.timecode(duration), value: value,
                            limits: 0...Double(max(1, frames)), step: 1, action: "Fade")
                .disabled(frames == 0)
        }
    }

    private func action(_ name: String, id: UUID, detach: Bool) -> some View {
        Button {
            guard !model.isDragging, model.selection == id else { return }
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

    private func colourPreset(_ name: String, _ basic: ColorAdjustment) -> some View {
        preset(name) { clip in
            clip.color = clip.color.replacingBasic(with: basic)
        }
    }

    private func preset(_ name: String, change: @escaping (inout Clip) -> Void) -> some View {
        let target = model.selection
        return Button {
            guard !model.isDragging, let target, model.selection == target else { return }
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
                           name: name, limits: limits, percent: percent, editingNumber: $editingNumber)
        }
    }

    @ViewBuilder
    private func effectPanels(_ clip: Clip, on track: Track, reader: ScrollViewProxy, viewport: CGFloat, width: CGFloat) -> some View {
        if !track.locked, track.kind == .video {
            if controls {
                EffectStack(model: model, clip: clip, reader: reader, viewport: viewport)
            } else {
                EffectBrowser(model: model, state: $browser, width: width, clip: clip, revealControls: revealControls)
            }
            if controls || browser.search == nil {
                CreativeLookControl(model: model, clip: clip, controls: controls, revealControls: revealControls)
                    .id(clip.id)
            }
        }
    }
}

/// Only one panel mounts these controls, including the scopes and keyframe observers.
struct ClipColourControls: View {
    let model: EditorModel
    let clip: Clip
    @Binding var showColour: Bool

    var body: some View {
        Group {
            ColourGrading(model: model, clip: clip)
                .id(clip.id)
            DisclosureGroup(isExpanded: $showColour) {
                if let media = model.project.mediaItem(clip.mediaID), media.kind == .video || media.kind == .image {
                    AutoToneButton(model: model, clip: clip).id(clip.id)
                }
                ForEach(ColorParameter.allCases.filter { $0.gradeSection == nil }, id: \.self) { parameter in
                    ColorParameterSlider(model: model, clip: clip, parameter: parameter,
                                         label: parameter.title, limits: parameter.range) {
                        $0.formatted(.number.precision(.fractionLength(2)))
                    }
                }
                let cleared = clip.color.replacingBasic(with: .identity)
                if !cleared.isIdentity {
                    Button {
                        guard model.selection == clip.id, !model.isDragging else { return }
                        model.player.pause()
                        model.adjustSelection("Reset basic colour") {
                            $0.color = $0.color.replacingBasic(with: .identity)
                        }
                    } label: {
                        Text("Reset basic colour").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(StudioButton())
                    .disabled(clip.color == cleared)
                    .accessibilityHint("Keeps your look, grading and their keyframes.")
                }
                Button {
                    guard model.selection == clip.id, !model.isDragging else { return }
                    model.player.pause()
                    model.adjustSelection("Reset all colour") { $0.color = .identity }
                } label: {
                    Text("Reset all colour").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(StudioButton())
                .disabled(clip.color.isIdentity)
                .accessibilityHint("Removes all colour settings, looks and colour keyframes.")
            } label: {
                Label("Colour", systemImage: "slider.horizontal.3")
                    .font(.footnote.weight(.semibold)).frame(minHeight: 44)
            }
        }
    }
}
