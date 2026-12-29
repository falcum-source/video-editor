import EditorCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The system picker grants access only to the selection. Don't create a
/// project while the person is still choosing, or on Cancel.
enum ProjectStartMedia {
    case photos([PhotosPickerItem])
    case files([URL])

    @MainActor
    func start(in session: AppSession) async throws {
        guard session.current == nil, !Task.isCancelled else { return }
        switch self {
        case .photos(let items): guard !items.isEmpty else { return }
        case .files(let urls): guard !urls.isEmpty else { return }
        }
        let name = Self.projectName(taken: session.store.summaries.map(\.name))
        let model = try session.newProject(name: name)
        // The editor shares this opening task. Returning Home before it
        // completes must never send these items to a different project.
        await model.open()
        guard session.current === model, model.isOpen, model.timelinePath.isEmpty else { return }
        switch self {
        case .photos(let items): await model.importPicked(items)
        case .files(let urls): await model.importFiles(urls)
        }
    }

    static func projectName(taken names: [String]) -> String {
        let taken = Set(names.map { $0.lowercased() })
        var name = "Untitled"
        var next = 2
        while taken.contains(name.lowercased()) {
            name = "Untitled \(next)"
            next += 1
        }
        return name
    }
}

struct ProjectStarter: View {
    let session: AppSession
    let empty: Bool
    @Binding var problem: String?
    let blank: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var height
    @State private var choosingPhotos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var choosingFiles = false

    var body: some View {
        Group {
            if empty {
                VStack(spacing: 16) {
                    if height != .compact { timelineMark }
                    Text("Start editing").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text("Choose media for a new project. Your first video sets the size and frame rate.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Studio.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    sources
                    Button(action: blank) {
                        Label("Blank project", systemImage: "slider.horizontal.3")
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 44)
                    }
                    .accessibilityHint("Set a name, canvas and frame rate before adding media.")
                    .accessibilityIdentifier("projects.blank")
                }
                .frame(maxWidth: 384)
            } else {
                let layout = typeSize > .large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                               : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    Text("New edit").font(.headline).accessibilityAddTraits(.isHeader)
                    sources.frame(maxWidth: 332)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .photosPicker(isPresented: $choosingPhotos, selection: $picked, selectionBehavior: .ordered,
                      matching: .any(of: [.videos, .images]), preferredItemEncoding: .current)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            start(.photos(items))
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.movie, .audio, .image, .gif, .webP],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): start(.files(urls))
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func start(_ selection: ProjectStartMedia) {
        // The library view disappears as soon as the project opens.
        Task { @MainActor in
            do { try await selection.start(in: session) }
            catch { problem = error.localizedDescription }
        }
    }

    private var sources: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10))
                                                  : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Button { choosingPhotos = true } label: {
                source("Photos", symbol: "photo.on.rectangle", primary: true)
            }
            .accessibilityLabel("Start from Photos")
            .accessibilityHint("Add your selection to a new timeline in the order you choose.")
            .accessibilityIdentifier("projects.photos")
            Button { choosingFiles = true } label: {
                source("Files", symbol: "folder", primary: false)
            }
            .accessibilityLabel("Start from Files")
            .accessibilityHint("Choose videos, images or audio for a new timeline.")
            .accessibilityIdentifier("projects.files")
        }
        .buttonStyle(.plain)
        .disabled(choosingPhotos || choosingFiles)
    }

    private func source(_ title: String, symbol: String, primary: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(title, systemImage: symbol).fixedSize()
            Text(title).fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(primary ? Studio.canvas : Color.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: empty ? 52 : 44)
        .background(primary ? Studio.sky : Studio.card, in: .rect(cornerRadius: 9))
        .contentShape(Rectangle())
    }

    private var timelineMark: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 4).fill(Studio.sky).frame(width: 42)
                RoundedRectangle(cornerRadius: 4).fill(Studio.lilac)
            }
            .frame(height: 22)
            RoundedRectangle(cornerRadius: 3).fill(Studio.mint).frame(height: 10)
        }
        .frame(width: 86, height: 60)
        .overlay {
            Rectangle().fill(.white).frame(width: 2, height: 54)
                .overlay(alignment: .top) {
                    Image(systemName: "arrowtriangle.down.fill").font(.caption2).offset(y: -2)
                }
                .offset(x: 10)
        }
        .accessibilityHidden(true)
    }
}
