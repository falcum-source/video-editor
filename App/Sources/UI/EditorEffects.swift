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
                            preset("Zoom in") { $0.transform.scale = 1.25 }
                            preset("Turn right") { $0.transform.rotation = 90 }
                            preset("Half opacity") { $0.opacity = 0.5 }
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
            adjustment("Scale", .scale, \.transform.scale, 0.1...4, percent: true)
            adjustment("Horizontal position", .x, \.transform.x, -1...1, percent: true)
            adjustment("Vertical position", .y, \.transform.y, -1...1, percent: true)
            adjustment("Rotation", .rotation, \.transform.rotation, -180...180)
            adjustment("Opacity", .opacity, \.opacity, 0...1, percent: true)
            preset("Reset picture settings") {
                $0.transform = .identity
                $0.opacity = 1
            }
        }

        if item.hasAudio {
            Divider()
            Toggle("Mute clip", isOn: Binding(
                get: { clip.muted },
                set: { muted in model.adjustSelection("Mute clip") { $0.muted = muted } }
            ))
            .frame(minHeight: 44)
            // NEEDS ENGINE: the audio mix must sample clip.volume(at:) for preview and export.
            adjustment("Volume", .volume, \.volume, 0...4, percent: true)
                .disabled(clip.muted)
            if track.kind == .video {
                action("Detach audio", id: clip.id, detach: true)
                    .disabled(clip.muted)
            }
        }
        action("Duplicate clip", id: clip.id, detach: false)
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
    private func adjustment(_ name: String, _ property: ClipProperty, _ path: WritableKeyPath<Clip, Double>,
                            _ limits: ClosedRange<Double>, percent: Bool = false) -> some View {
        if let clip = model.selectedClip {
            ClipAdjustment(model: model, player: model.player, clip: clip, property: property, path: path,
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
                MaskControls(model: model, clip: clip)
            } else {
                EffectBrowser(model: model, clip: clip, revealControls: revealControls)
            }
        }
    }
}
