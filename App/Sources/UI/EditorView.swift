import EditorCore
import SwiftUI

struct EditorView: View {
    @ObservedObject var model: EditorModel
    @Environment(\.scenePhase) private var phase

    @State private var showDetails = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let compact = size.height < 500
            let sidebar = UIDevice.current.userInterfaceIdiom == .pad && size.width > size.height
            let wide = sidebar && size.width >= 850 && !compact
            let monitorHeight = max(0, (size.height - (compact ? 88 : 136)) * (compact ? 0.58 : 0.54))

            VStack(spacing: 0) {
                HStack(spacing: 3) {
                    if sidebar {
                        mediaList.frame(width: min(320, size.width * 0.24))
                    }
                    VStack(spacing: 0) {
                        if !compact {
                            panelHeader("Program · \(model.project.name)", note: resolution)
                        }
                        preview
                        EditorTransport(model: model, player: model.player)
                            .frame(height: compact ? 44 : 48)
                    }
                    .background(Color(uiColor: .secondarySystemBackground))

                    if wide {
                        clipDetails.frame(width: min(300, size.width * 0.23))
                    }
                }
                .frame(height: monitorHeight + (compact ? 44 : 48))

                HStack(spacing: 0) {
                    EditorTools(model: model, showsTitles: !compact)
                    if compact && size.width >= 480 {
                        detailsButton
                    }
                }
                .frame(height: compact ? 44 : 56)
                .background(Color(uiColor: .tertiarySystemBackground))
                if !compact {
                    HStack(spacing: 0) {
                        panelHeader("Sequence", note: timecode(model.project.duration))
                        if !wide {
                            detailsButton
                        }
                    }
                    .background(Color(uiColor: .secondarySystemBackground))
                }
                trackList
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showDetails) {
            clipDetails
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .task { await model.open() }
        .onDisappear { model.close() }
        .onChange(of: phase) { _, value in
            if value == .background { model.close() }
        }
        .alert("Destinova Studio", isPresented: Binding(
            get: { model.message != nil },
            set: { if !$0 { model.message = nil } }
        )) {
            Button("OK") { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
    }

    private var resolution: String {
        let settings = model.project.settings
        return "\(settings.width) × \(settings.height)"
    }

    private func timecode(_ time: EditorCore.Time) -> String {
        model.project.settings.frameRate.timecode(time)
    }

    private func panelHeader(_ title: String, note: String? = nil) -> some View {
        HStack {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 36)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.accentColor).frame(height: 2)
                }
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if let note {
                Text(note).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
    }

    private var detailsButton: some View {
        Button {
            showDetails = true
        } label: {
            Text("Details")
                .font(.subheadline.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .padding(.trailing, 12)
        .accessibilityLabel("Clip details")
        .disabled(model.selectedClip == nil)
    }

    private var clipDetails: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                panelHeader("Clip details")
                if showDetails {
                    Button { showDetails = false } label: {
                        Text("Done").frame(minWidth: 44, minHeight: 44)
                    }
                    .padding(.trailing, 12)
                    .accessibilityLabel("Close details")
                }
            }
            Divider()
            ScrollView {
                if let clip = model.selectedClip {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(model.project.mediaItem(clip.mediaID)?.name ?? "Clip")
                            .font(.headline)
                        LabeledContent("Start", value: timecode(clip.start))
                        LabeledContent("End", value: timecode(clip.end))
                        LabeledContent("Duration", value: timecode(clip.duration))
                    }
                    .font(.caption.monospacedDigit())
                    .padding(12)
                } else {
                    Text("Select a clip to see its timing.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding()
                }
            }
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var preview: some View {
        ZStack {
            Color.black
            if !model.isOpen {
                ProgressView("Opening project…")
            } else if model.project.isEmpty {
                Label("Add media to begin", systemImage: "film")
                    .foregroundStyle(.secondary)
            } else {
                model.editorPreview
                    .aspectRatio(CGFloat(model.project.settings.width) /
                                 CGFloat(model.project.settings.height), contentMode: .fit)
                    .accessibilityLabel("Video preview")
            }
        }
        .clipped()
        .overlay(alignment: .topTrailing) {
            if model.isImporting {
                ProgressView("Importing…")
                    .padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(8)
            }
        }
    }

    private var mediaList: some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader("Project media", note: String(model.project.media.count))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.project.media) { item in
                        Button {
                            model.place(item.id)
                        } label: {
                            HStack {
                                Image(systemName: icon(for: item.kind))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 24)
                                Text(item.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Image(systemName: "plus").foregroundStyle(.secondary)
                            }
                            .padding(.horizontal)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add \(item.name) at playhead")
                        .disabled(!model.isOpen)
                        Divider().padding(.leading, 48)
                    }
                }
            }
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private func icon(for kind: MediaKind) -> String {
        switch kind {
        case .audio: return "waveform"
        case .video: return "film"
        case .image: return "photo"
        }
    }

    // Keep clips selectable until the scrollable timeline replaces this list.
    private var trackList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(model.project.tracks) { track in
                    HStack(spacing: 0) {
                        Label(track.name, systemImage: track.kind == .video ? "film" : "waveform")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .frame(width: 100, alignment: .leading)
                            .padding(.leading, 12)
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 4) {
                                ForEach(track.clips) { clip in
                                    let name = model.project.mediaItem(clip.mediaID)?.name ?? "Clip"
                                    Button {
                                        model.selection = model.selection == clip.id ? nil : clip.id
                                    } label: {
                                        Text(name).font(.caption).lineLimit(1)
                                            .padding(.horizontal, 12)
                                            .frame(minWidth: 44, minHeight: 44)
                                            .background(track.kind == .video ? Color.blue.opacity(0.58)
                                                        : Color.teal.opacity(0.48), in: .rect(cornerRadius: 5))
                                            .overlay {
                                                if model.selection == clip.id {
                                                    RoundedRectangle(cornerRadius: 5).strokeBorder(.white, lineWidth: 2)
                                                }
                                            }
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(name)
                                    .accessibilityIdentifier("editor.clip.\(clip.id)")
                                    .accessibilityAddTraits(model.selection == clip.id ? .isSelected : [])
                                    .disabled(track.locked)
                                }
                            }
                        }
                    }
                    .frame(height: 52)
                    .background(Color(uiColor: .secondarySystemBackground))
                }
            }
            .padding(.vertical, 4)
        }
    }
}
