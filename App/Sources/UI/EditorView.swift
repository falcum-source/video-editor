import EditorCore
import SwiftUI

struct EditorView: View {
    @ObservedObject var model: EditorModel
    @Environment(\.scenePhase) private var phase

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let compact = size.height < 500
            let sidebar = UIDevice.current.userInterfaceIdiom == .pad && size.width > size.height
            let rowHeight: CGFloat = compact ? 88 : 108
            let previewHeight = max(0, (size.height - rowHeight) * (compact ? 0.58 : 0.52))

            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if sidebar {
                        mediaList.frame(width: min(320, size.width * 0.3))
                        Divider()
                    }
                    preview
                }
                .frame(height: previewHeight)

                EditorTransport(model: model, player: model.player)
                    .frame(height: compact ? 44 : 52)
                    .background(Color(uiColor: .secondarySystemBackground))
                EditorTools(model: model, showsTitles: !compact)
                    .frame(height: compact ? 44 : 56)
                    .background(Color(uiColor: .tertiarySystemBackground))
                trackList
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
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
            Text("Project media").font(.headline).padding()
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
                                            .background(track.kind == .video ? Color.blue.opacity(0.35)
                                                        : Color.teal.opacity(0.35), in: .rect(cornerRadius: 5))
                                            .overlay {
                                                if model.selection == clip.id {
                                                    RoundedRectangle(cornerRadius: 5).strokeBorder(.white, lineWidth: 2)
                                                }
                                            }
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(name)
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
