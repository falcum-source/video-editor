import EditorCore
import SwiftUI
import UniformTypeIdentifiers

struct LookBrowser: View {
    @ObservedObject var model: EditorModel
    let clipID: UUID
    let applied: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var imported: [LUTLibrary.Imported] = []
    @State private var choosing = false
    @State private var loading = false
    @State private var problem: String?
    @State private var deleting: LUTLibrary.Imported?

    private var cubeType: UTType {
        guard let type = UTType(filenameExtension: "cube"), !type.isDynamic else { return .data }
        return type
    }

    private var current: LUTReference? { model.selectedClip?.color.lut }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Button {
                            apply(nil)
                        } label: {
                            Label("None", systemImage: current == nil ? "checkmark.circle.fill" : "circle")
                                .frame(minHeight: 44)
                        }
                        Spacer()
                        Button { choosing = true } label: {
                            Label("Import .cube", systemImage: "square.and.arrow.down")
                                .frame(minHeight: 44)
                        }
                    }
                    if loading { ProgressView("Importing look…") }
                    if let id = current?.importedID, !imported.contains(where: { $0.id == id }) {
                        Text("The file for this look is missing. Import the original .cube file again.")
                            .foregroundStyle(.orange)
                    }
                    Text("Built-in looks").font(.subheadline.bold())
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 124), spacing: 8)], spacing: 8) {
                        ForEach(model.builtInLooks, id: \.id) { look in
                            if let style = look.builtInLook {
                                Button { apply(look) } label: {
                                    VStack(alignment: .leading) {
                                        LookSample(style: style)
                                            .frame(height: 76)
                                            .clipShape(.rect(cornerRadius: 3))
                                        HStack {
                                            Text(look.name).lineLimit(2)
                                            if current?.id == look.id { Image(systemName: "checkmark") }
                                        }
                                        .font(.footnote.weight(.medium))
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                                    .background(LookPalette.card, in: RoundedRectangle(cornerRadius: 5))
                                    .overlay {
                                        if current?.id == look.id {
                                            RoundedRectangle(cornerRadius: 5).strokeBorder(LookPalette.accent, lineWidth: 2)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(look.name)
                                .accessibilityAddTraits(current?.id == look.id ? .isSelected : [])
                            }
                        }
                    }
                    Divider()
                    Text("Project looks").font(.subheadline.bold())
                    if imported.isEmpty {
                        Text("Import a .cube file to use it on clips in this project.")
                            .foregroundStyle(LookPalette.secondary)
                    }
                    ForEach(imported) { item in
                        importedRow(item)
                    }
                }
                .padding()
                .disabled(loading)
            }
            .background(Color(red: 0.10, green: 0.11, blue: 0.14))
            .navigationTitle("Looks (LUTs)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.frame(minHeight: 44).disabled(loading)
                }
            }
        }
        .tint(LookPalette.accent)
        .interactiveDismissDisabled(loading)
        .onAppear { imported = model.importedLUTs }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [cubeType]) { result in
            do {
                let url = try result.get()
                guard url.pathExtension.lowercased() == "cube" else {
                    problem = "Choose a .cube file."
                    return
                }
                loading = true
                problem = nil
                Task { @MainActor in
                    defer { loading = false }
                    do {
                        let look = try await model.importLUT(url: url)
                        imported = model.importedLUTs
                        apply(look)
                    } catch { problem = error.localizedDescription }
                }
            } catch { problem = error.localizedDescription }
        }
        .alert("Looks (LUTs)", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } }
        )) {
            Button("OK") {}
        } message: { Text(problem ?? "") }
        .alert("Delete project look?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { item in
            Button("Delete", role: .destructive) {
                if model.deleteImportedLUT(item.id) {
                    imported = model.importedLUTs
                } else {
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("This removes “\(item.name)” from this project. The original file stays in Files.")
        }
    }

    private func importedRow(_ item: LUTLibrary.Imported) -> some View {
        HStack {
            Button { apply(item.reference) } label: {
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.name)
                        if item.size > 0 {
                            Text(item.is3D ? "3D · \(item.size)³" : "1D · \(item.size)")
                                .font(.caption).foregroundStyle(LookPalette.secondary)
                        }
                    }
                    Spacer()
                    if current?.importedID == item.id { Image(systemName: "checkmark") }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(item.name)
            .accessibilityAddTraits(current?.importedID == item.id ? .isSelected : [])
            Button(role: .destructive) {
                if model.project.clipsUsingLUT(item.reference.id).isEmpty {
                    deleting = item
                } else {
                    problem = "Remove this look from every clip that uses it before deleting it."
                }
            } label: {
                Image(systemName: "trash").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Delete \(item.name)")
        }
        .padding(.leading, 10)
        .background(LookPalette.card, in: RoundedRectangle(cornerRadius: 5))
    }

    private func apply(_ look: LUTReference?) {
        guard model.selection == clipID, let clip = model.selectedClip else {
            problem = "Select the original clip to change its look."
            return
        }
        var replacement = look
        // Auditioning another look should keep the intensity animation on this shot.
        if let current {
            replacement?.intensity = current.intensity
            replacement?.intensityKeyframes = current.intensityKeyframes
        }
        guard model.setLUT(replacement) else {
            problem = "Couldn’t change the look. Check that the track is unlocked."
            return
        }
        if !clip.range.contains(model.player.time) { model.editorSeek(clip.start) }
        applied()
    }
}

// Use the same sample landscape for every look so differences in colour are easy to compare.
private struct LookSample: View {
    let style: BuiltInLook

    var body: some View {
        Canvas { context, size in
            func colour(_ r: Double, _ g: Double, _ b: Double) -> Color {
                let c = style.transform(SIMD3(r, g, b)).clamped(lowerBound: .zero, upperBound: .init(repeating: 1))
                return Color(red: c.x, green: c.y, blue: c.z)
            }
            let w = size.width, h = size.height
            let sky = Gradient(colors: [colour(0.13, 0.35, 0.61), colour(0.81, 0.66, 0.6), colour(1, 0.6, 0.25)])
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(sky, startPoint: .zero,
                                                                                     endPoint: CGPoint(x: 0, y: h * 0.75)))
            let sun = CGRect(x: w * 0.68, y: h * 0.3, width: h * 0.34, height: h * 0.34)
            context.fill(Path(ellipseIn: sun), with: .color(colour(1, 0.96, 0.78)))
            let ridge = Path { p in
                p.move(to: CGPoint(x: 0, y: h * 0.65))
                p.addLine(to: CGPoint(x: w * 0.26, y: h * 0.29))
                p.addLine(to: CGPoint(x: w * 0.64, y: h * 0.71))
                p.addLine(to: CGPoint(x: w, y: h * 0.53))
                p.addLine(to: CGPoint(x: w, y: h))
                p.addLine(to: CGPoint(x: 0, y: h))
                p.closeSubpath()
            }
            context.fill(ridge, with: .color(colour(0.18, 0.23, 0.35)))
            context.fill(Path(CGRect(x: 0, y: h * 0.74, width: w, height: h * 0.26)),
                         with: .color(colour(0.14, 0.45, 0.48)))
        }
        .accessibilityHidden(true)
    }
}
