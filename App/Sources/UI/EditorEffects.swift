import EditorCore
import SwiftUI

struct EditorEffects: View {
    @ObservedObject var model: EditorModel
    let controls: Bool
    let revealControls: () -> Void
    @State private var activeAdjustment: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let clip = model.selectedClip, let location = model.project.locate(clip.id) {
                    effectPanels(clip, on: model.project.tracks[location.track])
                    let track = model.project.tracks[location.track]
                    Text(model.project.mediaItem(clip.mediaID)?.name ?? "Clip")
                        .font(.headline).lineLimit(1)
                    if track.locked {
                        Text("Unlock the track to change this clip.")
                    } else if let item = model.project.mediaItem(clip.mediaID) {
                        if controls {
                            clipControls(clip, item: item, track: track)
                        } else if track.kind == .video {
                            Button(action: revealControls) {
                                Label("Motion", systemImage: "move.3d")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Open motion controls")
                        } else {
                            preset("Half volume") { $0.volume = 0.5 }
                            preset("Full volume") { $0.volume = 1 }
                        }
                    }
                    if controls {
                        Divider()
                        let rate = model.project.settings.frameRate
                        LabeledContent("Start", value: rate.timecode(clip.start))
                        LabeledContent("End", value: rate.timecode(clip.end))
                        LabeledContent("Duration", value: rate.timecode(clip.duration))
                    }
                } else {
                    Text("Select a clip on the timeline first.").foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.monospacedDigit())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .onDisappear { finishAdjustment() }
        .onChange(of: controls) { _, _ in finishAdjustment() }
    }

    @ViewBuilder
    private func clipControls(_ clip: Clip, item: MediaItem, track: Track) -> some View {
        if item.kind != .image {
            Menu {
                ForEach([0.05, 0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 4, 8, 12, 16, 20], id: \.self) { speed in
                    Button("\(speed.formatted())×") { model.setSpeed(speed) }
                }
            } label: {
                LabeledContent("Speed", value: "\(clip.speed.formatted())×")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Clip speed")
            .accessibilityValue("\(clip.speed.formatted()) times")
        }

        if track.kind == .video {
            Text("Motion").font(.headline)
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
            .buttonStyle(.bordered)
        }

        Divider()
        fadeSlider(clip, incoming: true)
        fadeSlider(clip, incoming: false)

        if let sound = model.soundClip(of: clip.id), let location = model.project.locate(sound.id) {
            let soundTrack = model.project.tracks[location.track]
            Divider()
            if sound.id != clip.id {
                Label("Audio · \(soundTrack.name)", systemImage: "link").font(.headline)
                fadeSlider(sound, incoming: true).disabled(soundTrack.locked)
                fadeSlider(sound, incoming: false).disabled(soundTrack.locked)
            }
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
            if track.kind == .video {
                action("Detach audio", id: clip.id, detach: true)
                    .disabled(soundTrack.locked || (clip.muted && sound.id == clip.id))
            }
        }
        ClipLinkAction(model: model, clip: clip, compact: false).buttonStyle(.bordered)
        action("Duplicate clip", id: clip.id, detach: false)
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
        .buttonStyle(.bordered)
    }

    private func finishAdjustment() {
        guard let name = activeAdjustment else { return }
        activeAdjustment = nil
        model.endDrag(name)
    }

    private func preset(_ name: String, change: @escaping (inout Clip) -> Void) -> some View {
        Button {
            model.adjustSelection(name, change)
            revealControls()
        } label: {
            Text(name).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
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
        }
    }
}
