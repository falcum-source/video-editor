import EditorCore
import SwiftUI

struct ProjectsView: View {
    @ObservedObject var session: AppSession
    @Environment(\.scenePhase) private var phase
    @State private var recovering: ProjectRecovery?
    @ObservedObject private var drafts: ConflictDrafts
    @State private var restoringDraft: ConflictDrafts.Entry?
    @State private var discardingDraft: ConflictDrafts.Entry?
    @ObservedObject private var store: ProjectStore
    @StateObject private var library: EditorModel
    @State private var creating = false
    @State private var transferring = false
    @State private var importRequest: ProjectImportRequest?
    @State private var archiving: ProjectSummary?
    @State private var renaming: ProjectSummary?
    @State private var deleting: ProjectDeletion?
    @State private var deletingDamaged: ProjectDeletion?
    @State private var name = ""
    @State private var problem: String?
    @State private var copying: UUID?
    @State private var opening: UUID?

    init(session: AppSession) {
        self.session = session
        self.store = session.store
        self.drafts = session.store.conflicts
        // Covers and import previews share one model without opening or saving a project.
        _library = StateObject(wrappedValue: EditorModel(project: Project(name: "Library"), store: session.store))
    }

    var body: some View {
        let lastID = session.lastProjectID
        let empty = store.summaries.isEmpty && session.recoveries.isEmpty && drafts.available.isEmpty
        NavigationStack {
            GeometryReader { area in
                ScrollView {
                    ForEach(drafts.available) { entry in
                        ConflictRecoveryCard(entry: entry, recover: { restoringDraft = entry },
                                             discard: { discardingDraft = entry })
                            .padding(.horizontal)
                    }
                    ForEach(session.recoveries) { item in
                        ProjectRecoveryCard(item: item, recover: { recovering = item },
                                            dismiss: { session.dismissRecovery(item) },
                                            delete: { name in reviewDeletion(item.id, name: name, fromRecovery: true) })
                            .padding(.horizontal)
                    }
                    ProjectStarter(session: session, empty: empty, problem: $problem) { creating = true }
                        .padding()
                        .frame(maxWidth: .infinity, minHeight: empty ? area.size.height : nil)
                    if !store.summaries.isEmpty {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 154, maximum: 300), spacing: 14)], spacing: 16) {
                            ForEach(store.summaries) { project in
                                card(project, lastOpened: project.id == lastID)
                            }
                        }
                        .padding([.horizontal, .bottom])
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(Studio.canvas)
            .overlay {
                if copying != nil || recovering != nil {
                    ProgressView(recovering == nil ? "Duplicating project…" : "Checking recovery…")
                        .padding(24)
                        .background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
            .navigationTitle("Projects")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        ExportQueueScreen(runner: library.exportQueue)
                    } label: {
                        Label("Export queue", systemImage: "list.bullet.rectangle")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { transferring = true } label: {
                        Label("Nearby transfer", systemImage: "antenna.radiowaves.left.and.right")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    OpenArchiveButton(session: session)
                    Button { importRequest = ProjectImportRequest() } label: {
                        Label("Import Project", systemImage: "square.and.arrow.down").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("Import Project")
                    Button { creating = true } label: {
                        Label("New Project", systemImage: "plus").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("New Project")
                }
            }
        }
        .disabled(restoringDraft != nil || opening != nil)
        .overlay {
            if restoringDraft != nil || opening != nil {
                VStack {
                    ProgressView(opening != nil ? "Opening project…" : "Recovering timeline…")
                    Button("Cancel") {
                        restoringDraft = nil
                        opening = nil
                    }.frame(minHeight: 44)
                }
                .padding()
                .background(.regularMaterial, in: .rect(cornerRadius: 8))
            }
        }
        .sheet(isPresented: $transferring, onDismiss: { session.nearby.sheetDismissed() }) {
            NearbySheet(transfer: session.nearby)
        }
        .sheet(item: $importRequest) { request in
            ProjectImportView(model: library, resuming: request.project) { project in
                importRequest = nil
                open(project.id)
            }
        }
        .sheet(item: $archiving) { project in
            ArchiveExportSheet(session: session, project: project)
        }
        .sheet(isPresented: $creating) {
            NewProjectView { name, settings in
                try session.newProject(name: name, settings: settings)
                creating = false
            }
        }
        #if DEBUG
        .onAppear { ProjectRecoveryCard.previewIfRequested(in: session) }
        #endif
        .disabled(copying != nil || recovering != nil)
        .onChange(of: phase, initial: true) { _, value in
            if value == .active { drafts.refresh() }
            if value == .background { opening = nil }
        }
        .onDisappear { opening = nil }
        .task(id: opening) {
            guard let opening else { return }
            defer { if !Task.isCancelled, self.opening == opening { self.opening = nil } }
            do {
                try await session.openFromLibrary(opening) { self.opening == opening && phase != .background }
            } catch {
                if !Task.isCancelled, self.opening == opening { problem = error.localizedDescription }
            }
        }
        .task(id: restoringDraft) {
            guard let entry = restoringDraft else { return }
            defer { if !Task.isCancelled, restoringDraft == entry { restoringDraft = nil } }
            do {
                let id = try await drafts.recover(entry, in: store)
                if !Task.isCancelled, session.current == nil { open(id) }
            } catch {
                if !Task.isCancelled { problem = "Draft kept. " + error.localizedDescription }
            }
        }
        .alert("Discard unsaved timeline?", isPresented: presented($discardingDraft), presenting: discardingDraft) { entry in
            Button("Discard draft", role: .destructive) {
                do { try drafts.discard(entry) }
                catch { drafts.refresh(); problem = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("Delete the unsaved edits to “\(entry.name ?? "Untitled")”? The saved project stays intact.")
        }
        .task(id: recovering) {
            guard let item = recovering else { return }
            defer { recovering = nil }
            // Another window may have repaired the project since launch. Check again in
            // a separate session so this window's dismissed notices stay dismissed.
            let check = AppSession(store: session.store)
            await check.checkForRecoveries()
            guard !Task.isCancelled, session.current == nil, session.recoveries.contains(item) else { return }
            guard check.recoveries.contains(item) else {
                session.dismissRecovery(item)
                problem = "This project changed since launch. Reopen the app to check it again."
                return
            }
            do { open(try session.recover(item)) }
            catch { problem = error.localizedDescription }
        }
        .task(id: copying) {
            guard let copying else { return }
            defer { self.copying = nil }
            do { try session.duplicateProject(copying) }
            catch { problem = error.localizedDescription }
        }
        .alert("Rename project", isPresented: presented($renaming), presenting: renaming) { project in
            TextField("Project name", text: $name)
            Button("Rename") {
                do { try session.renameProject(project.id, to: name) }
                catch { problem = error.localizedDescription }
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete project?", isPresented: presented($deleting), presenting: deleting) { project in
            if project.damaged {
                Button("Continue") { deletingDamaged = project }
            } else {
                Button("Delete", role: .destructive) { delete(project) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { project in
            if project.damaged {
                Text("“\(project.name)” is damaged. You may still be able to recover a saved version. Deleting it also erases those versions and its imported media.")
            } else {
                Text("“\(project.name)” and its imported copies of your media will be permanently deleted.")
            }
        }
        .alert("Delete damaged project?", isPresented: presented($deletingDamaged), presenting: deletingDamaged) { project in
            Button("Delete permanently", role: .destructive) { delete(project, confirmDamage: true) }
            Button("Cancel", role: .cancel) {}
        } message: { project in
            Text("Remove “\(project.name)”, all its versions and its media? This can’t be undone.")
        }
        .alert("Projects", isPresented: presented($problem)) {
            Button("OK") {}
        } message: { Text(problem ?? "") }
    }

    private func reviewDeletion(_ id: UUID, name: String, fromRecovery: Bool = false) {
        do {
            let review = try session.reviewDeletion(id, name: name)
            guard !fromRecovery || review.damaged else { throw ProjectStore.Failure.changed }
            deleting = review
        } catch { problem = error.localizedDescription }
    }

    private func delete(_ reviewed: ProjectDeletion, confirmDamage: Bool = false) {
        do { try session.deleteProject(reviewed, confirmDamage: confirmDamage) }
        catch { problem = error.localizedDescription }
    }

    private func presented<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func open(_ id: UUID) {
        if phase != .background, session.current == nil { opening = id }
    }

    private func relink(_ id: UUID) {
        // Summaries omit the media list. Read only the project the user chose.
        do {
            let project = try store.open(id)
            importRequest = ProjectImportRequest(project: project)
        } catch { problem = error.localizedDescription }
    }

    private func card(_ project: ProjectSummary, lastOpened: Bool) -> some View {
        let settings = project.settings
        let duration = settings.frameRate.timecode(project.duration)
        let modified = project.modified.formatted(date: .abbreviated, time: .omitted)
        let rate = settings.frameRate.framesPerSecond.formatted(.number.precision(.fractionLength(0...3)))
        let clips = project.clipCount == 1 ? "1 clip" : "\(project.clipCount) clips"
        let details: [String?] = [lastOpened ? "Last opened" : nil, duration, modified, clips,
                                  "\(settings.width) by \(settings.height)", "\(rate) fps"]
        return VStack(spacing: 0) {
            Button { open(project.id) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    ProjectCover(model: library, project: project)
                        .frame(height: 110)
                        .overlay(alignment: .topLeading) {
                            if lastOpened {
                                Text("Last opened").font(.caption2.weight(.semibold))
                                    .padding(5).background(.black.opacity(0.75))
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            Text(duration).font(.caption.monospacedDigit())
                                .padding(5).background(.black.opacity(0.75))
                        }
                    Text(project.name).font(.headline).lineLimit(1).padding(.horizontal, 10)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(project.name)")
            .accessibilityValue(details.compactMap { $0 }.joined(separator: ", "))
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(modified)
                    Text("\(settings.width) × \(settings.height)")
                    Text("\(rate) fps · \(clips)")
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .accessibilityHidden(true)
                Spacer(minLength: 0)
                Menu {
                    Button("Relink media", systemImage: "link") { relink(project.id) }
                    Button("Rename", systemImage: "pencil") {
                        name = project.name
                        renaming = project
                    }
                    Button("Export archive", systemImage: "archivebox") { archiving = project }
                    Button("Duplicate", systemImage: "plus.square.on.square") { copying = project.id }
                    Button("Delete", systemImage: "trash", role: .destructive) { reviewDeletion(project.id, name: project.name) }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Options for \(project.name)")
            }
            .padding(.leading, 10)
            .padding(.vertical, 6)
        }
        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 12))
        .clipShape(.rect(cornerRadius: 12))
    }
}
