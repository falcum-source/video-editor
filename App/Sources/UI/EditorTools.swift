import Accessibility
import Combine
import EditorCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct EditorTools: View {
    @ObservedObject var model: EditorModel
    let showsTitles: Bool
    let desktopZoom: TimelineZoom?
    let openVoiceOver: () -> Void
    @Binding var splitHint: SplitHint?

    @EnvironmentObject private var zoom: TimelineZoom
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showPhotos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var stickersOnly = false
    @State private var showExport = false
    @State private var showTitle = false
    @State private var showSequences = false
    @State private var showTemplates = false
    @State private var soundReview = false

    var body: some View {
        GeometryReader { area in
            let nested = !model.timelinePath.isEmpty
            let pathWidth = nested ? min(260, max(44, area.size.width * 0.30)) : 0
            let width = max(0, area.size.width - pathWidth)
            let pinned = PanelLayout.pinsExport(available: width)
            let desktop = desktopZoom != nil ||
                (UIDevice.current.userInterfaceIdiom == .pad && width >= 980 && typeSize <= .large)
            HStack(spacing: 0) {
                if nested {
                    SequencePath(model: model, width: pathWidth)
                }
                GeometryReader { strip in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            tools(wide: width >= 740, desktop: desktop,
                                  inline: desktop ? strip.size.width >= TimelineToolStrip.inlineWidth : width >= 980)
                                .frame(minWidth: strip.size.width, minHeight: strip.size.height,
                                       alignment: desktop ? .leading : .center)
                            if !pinned { exportButton(width: width, desktop: desktop) }
                        }
                    }
                    .accessibilityIdentifier("editor.tools")
                }
                if let desktopZoom {
                    if let clip = model.selectedClip, let location = model.project.locate(clip.id),
                       !model.project.tracks[location.track].locked {
                        ClipLinkAction(model: model, clip: clip, compact: true)
                    } else {
                        Color.clear.frame(width: 44, height: 44).allowsHitTesting(false)
                    }
                    Divider().frame(height: 28)
                    TimelineZoomButtons(zoom: desktopZoom)
                }
                if pinned {
                    Divider().frame(height: 28)
                    exportButton(width: width, desktop: desktop)
                }
            }
            .background(desktop ? WorkspaceStrip.surface : Studio.card)
        }
        .overlay(alignment: .top) { Divider() }
        .sheet(isPresented: $showExport) {
            ExportSheet(model: model, exporter: model.exporter)
        }
        .sheet(isPresented: $showTitle) {
            TitleInspector(model: model)
        }
    }

    private func exportButton(width: CGFloat, desktop: Bool) -> some View {
        Button {
            model.player.pause()
            showExport = true
        } label: {
            tool("Export", "square.and.arrow.up", wide: width >= 740, iconOnly: desktop || width < 180)
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(Studio.sky)
        .accessibilityLabel("Export video")
        .disabled(!model.isOpen || model.project.isEmpty || model.isImporting)
    }

    private func tools(wide: Bool, desktop: Bool, inline: Bool) -> some View {
        HStack(spacing: 0) {
            if desktop {
                DesktopTimelineTools(controls: zoom, selection: zoom.trimSelection)
                Rectangle().fill(WorkspaceStrip.edge).frame(width: 1, height: 24)
                    .frame(width: TimelineToolStrip.gap)
            }
            Menu {
                Button("Photos", systemImage: "photo.on.rectangle") { showPhotos = true }
                    .disabled(model.isImporting)
                Button("Stickers from Files", systemImage: "square.on.square.dashed") {
                    stickersOnly = true
                    showFiles = true
                }
                Button("Files", systemImage: "folder") { showFiles = true }
                Button("Graphic templates", systemImage: "rectangle.3.group") {
                    model.player.pause()
                    showTemplates = true
                }
                Button("Sequences", systemImage: "rectangle.stack") {
                    model.player.pause()
                    showSequences = true
                }
                .disabled(!model.canManageSequences)
                .accessibilityHint("Create, open or duplicate a sequence from Main.")
                Button("Adjustment layer", systemImage: "square.3.layers.3d") {
                    model.player.pause()
                    model.addAdjustmentLayer()
                }
                .disabled(model.isRecordingVoiceOver || model.exporter.isExporting)
                .accessibilityHint("Effects and colour apply to the tracks underneath.")
                Divider()
                PictureFitMenu(title: "Fit for new clips", fit: model.project.settings.defaultFit,
                               select: model.setDefaultFit)
            } label: {
                tool("Media", desktop ? "plus.square" : "plus.rectangle.on.rectangle", wide: wide, iconOnly: desktop)
            }
            .accessibilityLabel("Add media")
            .disabled(model.isImporting)
            .popover(isPresented: $showSequences) {
                SequenceBrowser(model: model)
            }
            .sheet(isPresented: $showTemplates) {
                GraphicTemplateBrowser(model: model)
            }

            Button {
                model.player.pause()
                showTitle = true
            } label: {
                tool("Title", desktop ? "textformat.alt" : "textformat", wide: wide, iconOnly: desktop)
            }
            .accessibilityLabel("Add title")

            Button {
                splitHint = SplitHint.split(in: model)
            } label: {
                tool("Split", "rectangle.split.2x1", wide: wide, iconOnly: desktop)
            }
            .accessibilityLabel("Split at playhead")
            .accessibilityHint("Splits the selected clip if it crosses the playhead, or all clips crossing it.")
            .disabled(!model.keyboardReady || model.project.isEmpty)

            ClipEditMenu(model: model, inline: inline, wide: wide, showsTitles: showsTitles,
                         compactActions: desktop)

            Group {
                Button { model.deleteSelection() } label: { tool("Delete", "trash", wide: wide, iconOnly: desktop) }
                    .accessibilityLabel("Delete selected clip")
                Button { model.deleteSelection(ripple: true) } label: {
                    tool("Ripple", desktop ? "delete.left" : "arrow.left.and.right", wide: wide, iconOnly: desktop)
                }
                .accessibilityLabel("Ripple delete")
                .accessibilityHint("Deletes the clip and closes the gap on its track.")
            }
            .disabled(model.selectedClip == nil)

            Menu {
                Button("Video track", systemImage: "film") { model.addTrack(.video) }
                Button("Audio track", systemImage: "waveform") { model.addTrack(.audio) }
            } label: {
                tool("Track", "rectangle.stack.badge.plus", wide: wide, iconOnly: desktop)
            }
            .accessibilityLabel("Add track")

            Button {
                model.player.pause()
                openVoiceOver()
            } label: {
                if desktop {
                    Label("Voice", systemImage: "mic")
                        .font(.caption.weight(.medium)).lineLimit(1)
                        .frame(width: TimelineToolStrip.voice, height: 44)
                        .contentShape(Rectangle())
                        .help("Voice-over")
                } else {
                    tool("Voice", "mic.fill", wide: wide)
                }
            }
            .accessibilityLabel("Voice-over")
            .accessibilityHint("Opens recording controls at the playhead.")
            .disabled(model.isImporting)

            Button {
                model.player.pause()
                soundReview = true
            } label: {
                tool("Sound", "waveform", wide: wide, iconOnly: desktop)
            }
            .accessibilityLabel("Silences and sync by sound")
            .accessibilityIdentifier("audio.review")
            .disabled(model.project.isEmpty || model.isRecordingVoiceOver || model.isDragging)
            .popover(isPresented: $soundReview) {
                TimelineSoundReview(model: model, progress: model.audioAnalysis)
                    .frame(idealWidth: 360, idealHeight: 450)
                    .presentationCompactAdaptation(.sheet)
            }

            if wide { Spacer(minLength: 0) }
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .foregroundStyle(desktop ? Color(red: 0.83, green: 0.85, blue: 0.89) : Color.primary)
        .disabled(!model.isOpen)
        .photosPicker(isPresented: $showPhotos, selection: $picked, selectionBehavior: .ordered,
                      matching: .any(of: [.videos, .images]), preferredItemEncoding: .current)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            model.player.pause()
            Task { await model.importPicked(items) }
        }
        .onChange(of: showFiles) { _, visible in
            if !visible { stickersOnly = false }
        }
        .fileImporter(isPresented: $showFiles,
                      allowedContentTypes: stickersOnly ? [.gif, .webP, .png] : [.movie, .audio, .image, .gif, .webP],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task { await model.importFiles(urls) }
            case .failure(let error):
                model.message = error.localizedDescription
            }
        }
    }

    private func tool(_ title: String, _ symbol: String, wide: Bool, iconOnly: Bool = false) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 3))
        return layout {
            Image(systemName: symbol).font(.system(size: wide ? 14 : 16, weight: .medium))
            if showsTitles && !iconOnly {
                Text(title).font(wide ? .caption : .caption2).lineLimit(1)
            }
        }
        .padding(.horizontal, wide && !iconOnly ? 10 : 2)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .help(title)
    }
}

struct SplitHint {
    let id = UUID()
    let text: String

    @MainActor
    static func split(in model: EditorModel) -> SplitHint? {
        guard model.keyboardReady, !model.project.isEmpty,
              !model.perform(actionID: "edit.split"), model.message == nil else { return nil }

        // The command can still split other tracks when the selected clip is elsewhere.
        // Only look up a reason if nothing changed.
        let cut = model.snappedPlayhead
        let crossing = model.clips(at: cut).filter { $0.start < cut }
        guard let clip = crossing.first(where: { $0.id == model.selection }) ?? crossing.first else {
            return SplitHint(text: "Drag the timeline until the playhead is inside a clip.")
        }
        let project = model.project
        for member in model.linkedClips(of: clip.id) {
            if let at = project.locate(member.id), project.tracks[at.track].locked {
                let name = project.tracks[at.track].name
                let target = (1...24).contains(name.count) ? name : "the track"
                return SplitHint(text: "Unlock \(target) to split here.")
            }
        }
        return SplitHint(text: "Couldn’t split here. Try another frame.")
    }
}

// Keep the hint outside the scrolling tool strip so it can wrap on narrow phones.
struct SplitHintBanner: View {
    @ObservedObject var model: EditorModel
    @Binding var hint: SplitHint?

    var body: some View {
        if let hint {
            Text(hint.text)
                .font(.footnote.weight(.medium))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.black.opacity(0.8), in: .rect(cornerRadius: 5))
                .padding(6)
                .allowsHitTesting(false)
                .accessibilityIdentifier("editor.splitHint")
                // A background media scan can update history before the first
                // hint has been read. Only a timeline change makes it obsolete.
                .onChange(of: model.project.tracks) { _, _ in self.hint = nil }
                .onChange(of: model.timelinePath) { _, _ in self.hint = nil }
                .onChange(of: model.selection) { _, _ in self.hint = nil }
                .onReceive(model.player.$time.removeDuplicates().dropFirst()) { _ in
                    if !model.player.isPlaying { self.hint = nil }
                }
                .task(id: hint.id) {
                    AccessibilityNotification.Announcement(hint.text).post()
                    try? await Task.sleep(for: .seconds(5))
                    if !Task.isCancelled { self.hint = nil }
                }
        }
    }
}

/// Keep a way out visible even when the tool strip has scrolled to its last button.
private struct SequencePath: View {
    @ObservedObject var model: EditorModel
    let width: CGFloat

    var body: some View {
        let names = model.timelineNames
        let current = names.last ?? "Sequence"
        Menu {
            ForEach(names.indices.dropLast(), id: \.self) { index in
                Button(names[index], systemImage: index == 0 ? "film" : "square.stack.3d.up") {
                    model.player.pause()
                    while model.timelinePath.count > index {
                        guard model.closeSequence() else { break }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.backward")
                if width >= 180 {
                    Text(names.dropLast().last ?? "Main").foregroundStyle(.secondary)
                    Image(systemName: "chevron.forward").font(.caption2)
                }
                if width >= 80 { Text(current).fontWeight(.semibold) }
            }
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(width: width, height: 44)
            .background(Studio.sky.opacity(0.10))
        }
        .tint(Studio.sky)
        .accessibilityLabel("Sequence path")
        .accessibilityIdentifier("sequence.path")
        .accessibilityValue(names.joined(separator: " › "))
        .accessibilityHint("Choose a parent timeline to return to its saved playhead.")
        .disabled(!model.isOpen || model.isDragging || model.isRecordingVoiceOver ||
                  model.isImporting || model.exporter.isExporting)
    }
}
