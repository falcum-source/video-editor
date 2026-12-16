import EditorCore
import SwiftUI

struct DialogueSubjectButton: View {
    let model: EditorModel
    let trackID: UUID
    let speaker: Int
    let name: String
    @State private var showing = false

    var body: some View {
        Button {
            model.player.pause()
            showing = true
        } label: {
            Image(systemName: "person.crop.rectangle")
                .foregroundStyle(Studio.sky)
                .frame(width: 46, height: 46)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Follow \(name)")
        .accessibilityHint("Choose this speaker on the frame at the playhead.")
        .accessibilityIdentifier("caption.speakers.follow.\(speaker)")
        .popover(isPresented: $showing) {
            DialogueSubjectPicker(model: model, trackID: trackID, speaker: speaker, name: name)
                .presentationCompactAdaptation(.sheet)
        }
    }
}

private struct DialogueSubjectPicker: View {
    let model: EditorModel
    let trackID: UUID
    let speaker: Int
    let name: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var shot: DialogueSubjectShot?
    @State private var region = DialogueSubjectRegion()
    @GestureState private var initial: DialogueSubjectRegion? = nil
    @State private var revision = 0
    @State private var failure: String?
    @State private var confirm = false
    @State private var job: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { stop(); dismiss() } label: {
                    Text("Cancel").frame(minWidth: 44, minHeight: 46).contentShape(Rectangle())
                }
                .accessibilityIdentifier("caption.follow.cancel")
                Spacer(minLength: 0)
                Text("Follow \(name)").fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    if let shot, shot.replacing > 0 { confirm = true }
                    else { track(approved: false) }
                } label: {
                    Text("Track").frame(minWidth: 44, minHeight: 46).contentShape(Rectangle())
                }
                .disabled(!region.selected || job != nil || shot == nil)
                .accessibilityIdentifier("caption.follow.track")
            }
            .padding(.horizontal, 12).background(Studio.header)
            if let shot {
                GeometryReader { geo in
                    if geo.size.width >= 500, geo.size.height < 380, !typeSize.isAccessibilitySize {
                        HStack(spacing: 10) {
                            viewer(shot).frame(width: geo.size.width * 0.56)
                            ScrollView { settings(shot) }
                        }
                    } else {
                        ScrollView {
                            viewer(shot).frame(height: min(300, max(145, geo.size.width * 9 / 16)))
                            settings(shot)
                        }
                    }
                }
                .disabled(job != nil)
                .overlay {
                    if job != nil {
                        DialogueSubjectProgress(progress: model.analysis, name: name)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Studio.canvas.opacity(0.88))
                    }
                }
                .alert("Replace position keyframes?", isPresented: $confirm) {
                    Button("Cancel", role: .cancel) {}
                    Button("Replace and track", role: .destructive) { track(approved: true) }
                } message: {
                    Text("Tracking replaces X and Y keys on \(captionCount(shot.replacing)) for \(name) in this shot.")
                }
            } else if let failure {
                ScrollView {
                    Text(failure).foregroundStyle(Studio.gold)
                    Text("Move the playhead to one visible video clip with \(name) in view and a caption for this speaker.")
                        .font(.caption).foregroundStyle(Studio.muted).padding(.vertical, 6)
                    Button("Try again") { self.failure = nil; revision += 1 }.buttonStyle(StudioButton())
                }.padding()
            } else {
                ProgressView("Loading picture…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .background(Studio.panel)
        .frame(idealWidth: 440, idealHeight: 510)
        .presentationBackground(Studio.panel)
        .presentationCornerRadius(8)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(510), .large])
        .interactiveDismissDisabled(job != nil)
        .task(id: revision) {
            do {
                let frame = try await model.dialogueSubject(trackID: trackID, speaker: speaker)
                guard !Task.isCancelled else { return }
                shot = frame
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .onDisappear(perform: stop)
    }

    private func captionCount(_ count: Int) -> String { count == 1 ? "1 caption" : "\(count) captions" }

    private func settings(_ shot: DialogueSubjectShot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(shot.name).lineLimit(1)
                Spacer()
                Text(model.project.settings.frameRate.timecode(shot.time)).monospacedDigit()
            }
            .font(.caption).foregroundStyle(Studio.muted)
            .padding(.vertical, 6)
            if let failure { Text(failure).foregroundStyle(Studio.gold).padding(.bottom, 6) }
            Text("Tap the head or draw a box around it. Drag inside to move.")
                .fixedSize(horizontal: false, vertical: true)
            dimension("Width", \.width)
            dimension("Height", \.height)
            HStack {
                Text("\(captionCount(shot.count)) in this shot")
                Spacer()
                Button { region = DialogueSubjectRegion(); failure = nil } label: {
                    Text("Reset").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("caption.follow.reset")
            }
            if shot.replacing > 0 {
                Text("Replaces position keys on \(captionCount(shot.replacing)).")
                    .foregroundStyle(Studio.gold).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("caption.follow.warning")
            }
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.bottom, 10)
    }

    private func dimension(_ label: String, _ key: WritableKeyPath<PictureBox, Double>) -> some View {
        let value = region.box[keyPath: key].formatted(.percent.precision(.fractionLength(0)))
        return HStack {
            Text(label).frame(minWidth: 46, alignment: .leading)
            Slider(value: Binding(get: { region.box[keyPath: key] }, set: {
                region.change(key, to: $0)
            }), in: 0.04...1, step: 0.01)
            .frame(minHeight: 44)
            .accessibilityLabel("Box \(label.lowercased())")
            .accessibilityValue(value)
            Text(value).monospacedDigit().frame(minWidth: 38, alignment: .trailing)
        }
    }

    private func viewer(_ shot: DialogueSubjectShot) -> some View {
        let box = region.box
        return Image(uiImage: shot.image)
            .resizable().scaledToFit()
            .overlay {
                GeometryReader { proxy in
                    let size = proxy.size
                    Rectangle().strokeBorder(Studio.gold, lineWidth: 2)
                        .background(Studio.gold.opacity(0.12))
                        .frame(width: size.width * CGFloat(box.width), height: size.height * CGFloat(box.height))
                        .position(x: size.width * CGFloat(0.5 + box.centerX), y: size.height * CGFloat(0.5 + box.centerY))
                        .opacity(region.selected ? 1 : 0)
                    Color.clear.contentShape(Rectangle())
                        .highPriorityGesture(DragGesture(minimumDistance: 0)
                            .updating($initial) { _, start, _ in
                                if start == nil { start = region }
                            }
                            .onChanged { drag in
                                let start = initial ?? region
                                region.drag(from: drag.startLocation, to: drag.location, size: size, initial: start)
                            })
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Speaker box")
            .accessibilityIdentifier("caption.follow.picture")
            .accessibilityValue(region.selected
                ? "X \(Int(((0.5 + box.centerX) * 100).rounded()))%, Y \(Int(((0.5 + box.centerY) * 100).rounded()))%"
                : "No selection")
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Select the centre, then use the move actions and size sliders.")
            .accessibilityAction {
                region.change(\.centerX, to: 0)
                region.change(\.centerY, to: 0)
            }
            .accessibilityAction(named: "Move left") { region.change(\.centerX, to: box.centerX - 0.05) }
            .accessibilityAction(named: "Move right") { region.change(\.centerX, to: box.centerX + 0.05) }
            .accessibilityAction(named: "Move up") { region.change(\.centerY, to: box.centerY - 0.05) }
            .accessibilityAction(named: "Move down") { region.change(\.centerY, to: box.centerY + 0.05) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
    }

    private func track(approved: Bool) {
        guard let shot, job == nil, region.selected else { return }
        failure = nil
        let box = region.box
        job = Task { @MainActor in
            do {
                let count = try await model.followDialogueSubject(shot, region: box, replacing: approved)
                guard !Task.isCancelled else { return }
                if count > 0 { dismiss() }
                else { failure = "No captions followed this box. Try a clearer view of the head." }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            job = nil
        }
    }

    private func stop() {
        job?.cancel()
        job = nil
    }
}

private struct DialogueSubjectProgress: View {
    @ObservedObject var progress: AnalysisProgress
    let name: String

    var body: some View {
        if progress.kind == .track {
            ProgressView(value: progress.fraction) { Text("Following \(name)…") }.padding()
        } else {
            ProgressView("Following \(name)…")
        }
    }
}
