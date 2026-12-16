import SwiftUI

struct PhotoBrowser: View {
    @ObservedObject var model: EditorModel

    let minimum: CGFloat
    var leadingInset: CGFloat = 0

    var body: some View {
        GalleryContent(model: model, minimum: minimum, leadingInset: leadingInset).equatable()
    }
}

// Meter readings, scope images and timeline edits don't change what the Photos grid displays.
// Compare snapshots, since both views refer to the same live model during an edit.
private struct GalleryContent: View, Equatable {
    private let model: EditorModel
    private let modelID: ObjectIdentifier
    private let isOpen: Bool
    private let isImporting: Bool

    private let minimum: CGFloat
    private let leadingInset: CGFloat

    init(model: EditorModel, minimum: CGFloat, leadingInset: CGFloat) {
        self.leadingInset = leadingInset
        self.minimum = minimum
        self.model = model
        modelID = ObjectIdentifier(model)
        isOpen = model.isOpen
        isImporting = model.isImporting
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.modelID == rhs.modelID && lhs.minimum == rhs.minimum && lhs.leadingInset == rhs.leadingInset
            && lhs.isOpen == rhs.isOpen && lhs.isImporting == rhs.isImporting
    }

    @ObservedObject private var gallery = PhotoGallery.shared
    @Environment(\.scenePhase) private var phase
    @State private var choosing = false
    @State private var selection = GallerySelection()
    // Keep automated screenshots free of system prompts and personal photos.
    private static let requestOnOpen = !ProcessInfo.processInfo.arguments.contains("-demo")
    @State private var requested = GalleryContent.requestOnOpen

    var body: some View {
        VStack(spacing: 0) {
            if requested && gallery.authorization.canRead {
                library
            } else {
                access.padding(.top, leadingInset > 0 ? 45 : 0)
            }
        }
        .task(id: requested) {
            if requested { await gallery.requestAccess() }
        }
        .onChange(of: phase) { _, value in
            if requested && value == .active { gallery.refreshAccess() }
        }
        .onChange(of: gallery.authorization) { _, access in
            if !access.canRead { cancelSelection() }
        }
        .onChange(of: isImporting) { _, importing in
            if importing { cancelSelection() }
        }
        .onDisappear { gallery.stopCachingAll() }
    }

    private var access: some View {
        ScrollView {
            VStack(spacing: 8) {
                if minimum >= 96 {
                    Image(systemName: "photo.on.rectangle.angled").font(.title2).accessibilityHidden(true)
                }
                if !requested {
                    accessButton("Browse Photos") { requested = true }
                        .accessibilityIdentifier("gallery.request")
                } else if gallery.authorization == .denied {
                    Text("To browse your library, allow Photos access in Settings.")
                    accessButton("Open Settings") { gallery.openSettings() }
                } else if gallery.authorization == .restricted {
                    Text("Photo library access is restricted on this device.")
                } else {
                    Text("Waiting for Photos access…")
                }
                Text("You can also choose Photos or Files from the Media menu.")
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(minimum < 96 ? 4 : 16)
        }
    }

    @ViewBuilder private func accessButton(_ title: String, action: @escaping () -> Void) -> some View {
        if minimum < 96 {
            Button(action: action) {
                Text(title).font(.footnote.weight(.semibold))
                    .foregroundStyle(Studio.sky)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(WorkspaceStrip.surface)
                    .overlay { Rectangle().strokeBorder(WorkspaceStrip.edge) }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Button(title, action: action).buttonStyle(.borderedProminent).controlSize(.large)
        }
    }

    private var galleryFilter: some View {
        Picker("Show", selection: $gallery.filter) {
            Text("All").tag(GalleryFilter.all)
            Text("Videos").tag(GalleryFilter.videos)
            Text("Photos").tag(GalleryFilter.photos)
        }
    }

    private func galleryTools(width: CGFloat) -> some View {
        let narrow = width < 220
        let albumName = gallery.album?.title ?? "Albums"
        let filterName = gallery.filter == .all ? "All" : (gallery.filter == .videos ? "Videos" : "Photos")
        return HStack(spacing: 0) {
            Menu {
                if narrow { galleryFilter.pickerStyle(.inline) }
                ForEach(gallery.albums) { album in
                    Button { gallery.show(album) } label: {
                        let name = "\(album.title) (\(album.count))"
                        if gallery.album?.id == album.id { Label(name, systemImage: "checkmark") }
                        else { Text(name) }
                    }
                }
            } label: {
                ViewThatFits {
                    HStack(spacing: 4) {
                        Text(albumName).fixedSize()
                        Image(systemName: "chevron.down")
                    }
                    Image(systemName: "photo.on.rectangle").font(.system(size: 16))
                }
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel(narrow ? "Choose album and filter" : "Choose album")
            .accessibilityValue(narrow ? albumName + ", " + filterName : albumName)
            if !narrow {
                Menu { galleryFilter } label: {
                    Image(systemName: gallery.filter == .all ? "line.3.horizontal.decrease.circle" :
                            "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 16)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Filter gallery")
                .accessibilityValue(filterName)
            }
            if choosing {
                Button(action: cancelSelection) {
                    Image(systemName: "xmark").font(.system(size: 16)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Cancel selection")
                Button { add(selection.ids) } label: {
                    ViewThatFits {
                        Text("Add \(selection.ids.count)").fixedSize()
                        Text("+\(selection.ids.count)").font(.system(size: 14, weight: .medium)).fixedSize()
                        Image(systemName: "plus").font(.system(size: 16))
                    }
                    .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Add \(selection.ids.count)")
                .disabled(selection.ids.isEmpty)
            } else {
                Button { choosing = true } label: {
                    ViewThatFits {
                        Text("Select").fixedSize()
                        Image(systemName: "checkmark.circle").font(.system(size: 16))
                    }
                    .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Select")
            }
        }
        .font(.footnote.weight(.semibold))
        .padding(.horizontal, narrow ? 4 : 10)
        .disabled(isImporting)
    }

    private var library: some View {
        VStack(spacing: 0) {
            GeometryReader { area in galleryTools(width: area.size.width) }
                .frame(height: 44)
                .padding(.leading, leadingInset)
            ScrollView {
                if gallery.authorization == .limited {
                    Button {
                        gallery.chooseMoreItems()
                    } label: {
                        Label("Select more photos", systemImage: "plus.circle").frame(minHeight: 44)
                    }
                    .font(.footnote)
                }
                if gallery.items.isEmpty {
                    Text("No matching items").font(.footnote).foregroundStyle(.secondary).padding()
                } else {
                    grid(gallery.items)
                        .id(gallery.album?.id)
                        .disabled(!isOpen || isImporting)
                }
            }
        }
    }

    // Capture one fetch result for both count and lookup, even if the library changes during a scroll.
    private func grid(_ items: GalleryItems) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum, maximum: 156), spacing: 4)], spacing: 4) {
            ForEach(0..<items.count, id: \.self) { index in
                let item = items.item(at: index)
                let order = selection.positions[item.id]
                Button {
                    if !choosing { add([item.id]) }
                    else { selection.toggle(item.id) }
                } label: {
                    GalleryTile(item: item, index: index, items: items, choosing: choosing, order: order)
                }
                .buttonStyle(.plain)
                .id(item.id)
                .accessibilityLabel(GalleryTile.description(of: item))
                .accessibilityValue(order.map { "Selected, number \($0 + 1)" } ?? "")
                .accessibilityHint(choosing ? "Toggle selection" : "Add at playhead or drag to the timeline")
                .onDrag { GalleryTransfer.provider(for: order == nil ? [item.id] : selection.ids) }
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
    }

    private func cancelSelection() {
        selection = GallerySelection()
        choosing = false
    }

    private func add(_ ids: [String]) {
        guard model.isOpen, !model.isImporting, !ids.isEmpty else { return }
        model.player.pause()
        Task { await model.importFromGallery(ids) }
    }
}

// Keep import and drag order stable without scanning the selection for every visible tile.
private struct GallerySelection {
    private(set) var ids: [String] = []
    private(set) var positions: [String: Int] = [:]

    mutating func toggle(_ id: String) {
        if let index = positions.removeValue(forKey: id) {
            ids.remove(at: index)
            for i in index..<ids.count { positions[ids[i]] = i }
        } else {
            positions[id] = ids.count
            ids.append(id)
        }
    }
}

private struct GalleryTile: View {
    let item: GalleryItem
    let index: Int
    let items: GalleryItems
    let choosing: Bool
    let order: Int?
    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: UIImage?
    @State private var needsCloud = false
    @State private var cancel: (() -> Void)?

    var body: some View {
        Color.black
            .aspectRatio(4.0 / 3, contentMode: .fit)
            .overlay {
                if let thumbnail { Image(uiImage: thumbnail).resizable().scaledToFit() }
                else if needsCloud { Image(systemName: "icloud.and.arrow.down").foregroundStyle(.secondary) }
                else { Image(systemName: item.isVideo ? "video" : "photo").foregroundStyle(.secondary) }
            }
            .clipped()
            .overlay(alignment: .bottom) {
                let duration = Text(Self.duration(item)).monospacedDigit().lineLimit(1)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 3) {
                        if item.isFavorite { Image(systemName: "heart.fill") }
                        Spacer(minLength: 0)
                        if item.isSlowMotion { Image(systemName: "slowmo") }
                        if item.isVideo { duration.fixedSize() }
                    }
                    if item.isVideo {
                        duration.minimumScaleFactor(0.65).frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .foregroundStyle(.white)
                .font(.caption2.weight(.semibold))
                .padding(4)
                .background(.linearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            }
            .overlay(alignment: .topTrailing) {
                if choosing {
                    if let order {
                        Text("\(order + 1)").font(.caption.bold()).padding(6)
                            .background(Color.accentColor, in: Capsule()).padding(4)
                    } else {
                        Image(systemName: "circle").shadow(radius: 2).padding(5)
                    }
                }
            }
            .overlay { if order != nil { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) } }
            .contentShape(Rectangle())
            .onAppear {
                let gallery = PhotoGallery.shared
                let size = CGSize(width: 156 * displayScale, height: 117 * displayScale)
                // Prefetch one block ahead, releasing it when its anchor scrolls away.
                let next = (index + 8)..<(index + 16)
                if index.isMultiple(of: 8) { gallery.startCaching(items, range: next, size: size) }
                let request = gallery.thumbnail(for: item, size: size) { image, inCloud in
                    if let image { thumbnail = image }
                    needsCloud = image == nil && inCloud
                }
                cancel = {
                    gallery.cancelThumbnail(request)
                    if index.isMultiple(of: 8) { gallery.stopCaching(items, range: next, size: size) }
                }
            }
            .onDisappear {
                cancel?()
                cancel = nil
                thumbnail = nil
                needsCloud = false
            }
    }

    private static func duration(_ item: GalleryItem) -> String {
        guard let seconds = Int(exactly: item.duration.rounded()), seconds >= 0 else { return "–:––" }
        if seconds >= 3600 {
            return String(format: "%ld:%02ld:%02ld", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%ld:%02ld", seconds / 60, seconds % 60)
    }

    static func description(of item: GalleryItem) -> String {
        var label = item.isVideo ? "Video, \(duration(item))" : "Photo"
        if item.isSlowMotion { label += ", slow motion" }
        if item.isFavorite { label += ", favorite" }
        if let date = item.creationDate { label += ", " + date.formatted() }
        return label
    }
}

struct MediaImportProgress: View {
    @ObservedObject var progress: GalleryImportProgress

    var body: some View {
        if progress.isRunning {
            HStack(spacing: 8) {
                ProgressView(value: progress.fraction) {
                    Text("Importing \(max(1, progress.current)) of \(progress.total)")
                        .font(.footnote.monospacedDigit())
                }
                .frame(maxWidth: 164)
                if progress.canCancel {
                    Button { progress.cancel() } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel Photos import")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .allowsHitTesting(progress.canCancel)
        } else {
            ProgressView("Importing…").padding(10).allowsHitTesting(false)
        }
    }
}
