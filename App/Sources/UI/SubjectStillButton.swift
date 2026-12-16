import EditorCore
import SwiftUI

struct SubjectStillButton: View {
    let model: EditorModel
    let clip: Clip
    @State private var showing = false
    @State private var anchor = Time.zero

    var body: some View {
        Button {
            guard model.selection == clip.id, let item = model.project.mediaItem(clip.mediaID) else { return }
            model.player.pause()
            anchor = model.player.time
            if let message = SubjectStillPolicy.restriction(clip, item: item, at: anchor) {
                model.message = message
            } else {
                showing = true
            }
        } label: {
            Label("Cutout still", systemImage: "photo.badge.plus")
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(Studio.sky).background(Studio.card)
                .overlay { Rectangle().strokeBorder(Studio.line).allowsHitTesting(false) }
        }
        .disabled(!model.isOpen || model.isDragging || model.isImporting || model.isRecordingVoiceOver
                  || model.exporter.isExporting)
        .accessibilityIdentifier("roto.still")
        .popover(isPresented: $showing) {
            SubjectStillReview(model: model, clip: clip, anchor: anchor)
                .frame(idealWidth: 416, idealHeight: 490)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.height(490), .large])
                .presentationBackground(Studio.panel)
                .preferredColorScheme(.dark)
        }
    }
}

private struct SubjectStillReview: View {
    private enum Job: Equatable { case scan, pick(Int), save }
    let model: EditorModel
    let clip: Clip
    let anchor: Time
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var scan = SubjectStillScan()
    @State private var source: SubjectStillSource?
    @State private var frame: CGImage?
    @State private var labels: SubjectStillMap?
    @State private var review: CGImage?
    @State private var job: Job?
    @State private var running: Task<Void, Never>?
    @State private var problem: String?
    @State private var result: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Cutout still").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    running?.cancel()
                    dismiss()
                } label: {
                    Text(result == nil ? "Cancel" : "Done").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityIdentifier("roto.still.close")
            }
            .padding(.horizontal, 12)
            .background(Studio.header)
            ScrollView {
                VStack(spacing: 10) {
                    if let image = review ?? frame {
                        picture(image)
                        Text("\(image.width) × \(image.height)  ·  SDR PNG  ·  One frame")
                            .font(.caption).foregroundStyle(Studio.muted)
                    }
                    if let result {
                        Text(result).foregroundStyle(Studio.mint)
                    } else if job != nil {
                        ProgressView(job == .save ? "Adding still…" : "Finding subject…")
                            .frame(minHeight: 44)
                    } else if review != nil {
                        Text("Check the transparent edges. The original clip stays unchanged.")
                        Button { begin(.save) } label: {
                            Text("Add to Project Media")
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(Studio.canvas).background(Studio.sky)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("roto.still.add")
                        Button {
                            review = nil
                            problem = nil
                        } label: {
                            Text("Choose again").frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("roto.still.again")
                    } else if let labels {
                        Text("Tap a subject on the original frame. Grades and placement are left out.")
                        Menu {
                            ForEach(Array(labels.choices.enumerated()), id: \.element.id) { index, choice in
                                Button("Subject \(index + 1) · \(position(choice))") { begin(.pick(choice.id)) }
                            }
                        } label: {
                            Label("Choose subject", systemImage: "chevron.down")
                                .frame(maxWidth: .infinity, minHeight: 44).background(Studio.header)
                        }
                        .accessibilityIdentifier("roto.still.choose")
                    }
                    if let problem { Text(problem).foregroundStyle(Studio.gold) }
                }
                .multilineTextAlignment(.center)
                .padding(12)
            }
        }
        .font(.subheadline).tint(Studio.sky)
        .background(Studio.panel)
        .onAppear { if source == nil { begin(.scan) } }
        .onDisappear { running?.cancel() }
        .onChange(of: phase) { _, value in
            if value == .background {
                running?.cancel()
                dismiss()
            }
        }
    }

    private func position(_ choice: SubjectStillMap.Choice) -> String {
        let x = choice.x < 0.33 ? "left" : (choice.x > 0.67 ? "right" : "center")
        let y = choice.y < 0.33 ? "Top" : (choice.y > 0.67 ? "Bottom" : "Middle")
        return "\(y) \(x)"
    }

    private func picture(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1)
            .resizable().scaledToFit()
            .background {
                Canvas { context, size in
                    let side: CGFloat = 12
                    for row in 0..<Int(ceil(size.height / side)) {
                        for col in 0..<Int(ceil(size.width / side)) where (col + row).isMultiple(of: 2) {
                            let box = CGRect(x: CGFloat(col) * side, y: CGFloat(row) * side, width: side, height: side)
                            context.fill(Path(box), with: .color(.white.opacity(0.12)))
                        }
                    }
                }
                .background(Studio.header)
            }
            .overlay {
                if let labels, review == nil, job == nil {
                    GeometryReader { geometry in
                        Color.clear.contentShape(Rectangle()).onTapGesture { point in
                            if let id = labels.label(x: point.x / geometry.size.width, y: point.y / geometry.size.height) {
                                begin(.pick(id))
                            } else {
                                problem = "Tap inside a subject or choose one below."
                            }
                        }
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(review == nil ? "Source frame" : "Transparent cutout")
            .accessibilityIdentifier(review == nil ? "roto.still.source" : "roto.still.review")
            .frame(maxHeight: 250)
    }

    @MainActor
    private func begin(_ job: Job) {
        guard running == nil else { return }
        self.job = job
        problem = nil
        running = Task { @MainActor in
            await run(job)
            self.job = nil
            running = nil
        }
    }

    @MainActor
    private func run(_ job: Job) async {
        do {
            switch job {
            case .scan:
                let capture = try await model.subjectStillSource(clip, at: anchor)
                let (image, map) = try await scan.scan(capture)
                guard capture.current(in: model) else { throw SubjectStillError.changed }
                source = capture
                frame = image
                labels = map
            case .pick(let id):
                guard let source, source.current(in: model) else { throw SubjectStillError.changed }
                let image = try await scan.extract(id)
                guard source.current(in: model) else { throw SubjectStillError.changed }
                review = image
            case .save:
                guard let review, let source else { throw SubjectStillError.changed }
                let saved = try await model.addSubjectStill(review, source: source)
                scan = SubjectStillScan()
                frame = nil
                labels = nil
                result = saved ? "Added to Project Media." : "Added to Project Media. The project still needs saving."
            }
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }
}
