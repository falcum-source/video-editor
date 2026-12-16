import EditorCore
import SwiftUI

struct SequenceBrowser: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var copy: UUID?

    // Leave room for compact sheet scaling while keeping 44 pt touch targets.
    private let target: CGFloat = 48

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Label("Sequences", systemImage: "rectangle.stack")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: target, height: target).contentShape(Rectangle())
                }
                .accessibilityLabel("Close sequences")
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("Sequence name", text: $name)
                                .padding(.horizontal, 10)
                                .frame(minHeight: target)
                                .background(Studio.canvas, in: .rect(cornerRadius: 5))
                                .submitLabel(.done)
                                .onSubmit { create() }
                            Button(action: create) {
                                ViewThatFits(in: .horizontal) {
                                    Label("New sequence", systemImage: "plus").fixedSize()
                                    Image(systemName: "plus")
                                }
                                .frame(minWidth: target - 16, minHeight: target)
                            }
                            .buttonStyle(StudioButton(emphasized: true))
                            .accessibilityLabel("New sequence")
                            .accessibilityHint("Creates and opens an empty timeline.")
                        }
                        if model.rootProject.nested.isEmpty {
                            Text("Start a separate timeline. Leave the name blank to number it automatically.")
                                .foregroundStyle(Studio.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 6)
                        }
                        ForEach(model.rootProject.nested) { sequence in
                            row(sequence).id(sequence.id)
                        }
                    }
                    .disabled(!model.canManageSequences)
                }
                .onChange(of: copy) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        }
        .font(.footnote)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .background(Studio.panel)
        .tint(Studio.sky)
        .frame(idealWidth: 360, idealHeight: 324)
        .presentationCompactAdaptation(.sheet)
        .presentationDetents([.height(324), .large])
    }

    private func create() {
        if model.canManageSequences, model.newSequence(name: name) != nil { dismiss() }
    }

    private func row(_ sequence: NestedSequence) -> some View {
        let multicam = sequence.multicam != nil
        let duration = model.rootProject.settings.frameRate.timecode(sequence.duration)
        return HStack(spacing: 0) {
            Button {
                if model.canManageSequences, model.openSequence(sequence.id) { dismiss() }
            } label: {
                HStack {
                    Image(systemName: multicam ? "rectangle.split.2x2" : "film")
                        .foregroundStyle(Studio.sky)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sequence.name).lineLimit(1).truncationMode(.middle)
                        Text(multicam ? "Multicam · copies open as regular sequences" : duration)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Studio.muted)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption2)
                }
                .padding(8)
                .frame(minHeight: target)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(sequence.name)")
            .accessibilityValue(multicam ? "Multicam, \(duration)" : duration)
            Divider().frame(height: 24)
            Button { copy = model.duplicateSequence(sequence.id) } label: {
                Image(systemName: "plus.square.on.square").frame(width: target, height: target).contentShape(Rectangle())
            }
            .accessibilityLabel("Duplicate \(sequence.name)")
            .accessibilityHint(multicam ? "Creates a regular sequence without multicam switching." : "Adds an independent copy.")
        }
        .background(copy == sequence.id ? Studio.header : Studio.card, in: .rect(cornerRadius: 5))
    }
}

extension EditorModel {
    var canManageSequences: Bool {
        timelinePath.isEmpty && isOpen && !isDragging && !isImporting && !isRecordingVoiceOver && !exporter.isExporting
    }
}
