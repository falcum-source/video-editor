import SwiftUI

/// Both Home entry points use the same exit request. Wait only after the user
/// asks to leave, and stop waiting if an import or save needs attention.
struct ProjectExit: ViewModifier {
    @ObservedObject var model: EditorModel
    let request: Bool
    let showProjects: () -> Void
    @State private var waiting = false
    @State private var confirmStop = false

    func body(content: Content) -> some View {
        content
            .disabled(waiting)
            .onChange(of: request) { _, _ in
                guard !model.isDragging, !waiting else { return }
                if model.isRecordingVoiceOver {
                    confirmStop = true
                } else {
                    leaveWhenReady()
                }
            }
            .alert("Stop recording and go Home?", isPresented: $confirmStop) {
                Button("Stop and save") {
                    guard model.voiceOverElapsed >= EditorModel.shortestVoiceOver else { return }
                    model.stopVoiceOver()
                    leaveWhenReady()
                }
                .disabled(model.voiceOverElapsed < EditorModel.shortestVoiceOver)
                Button("Keep recording", role: .cancel) {}
            } message: {
                Text("The take will be added to this timeline before you leave.")
            }
            .onChange(of: model.isRecordingVoiceOver) { _, recording in
                if !recording { confirmStop = false }
            }
            .onChange(of: model.readyToLeave) { _, ready in
                if waiting && ready { leaveWhenReady() }
            }
            .onChange(of: model.message) { _, message in
                if message != nil { waiting = false }
            }
            .overlay(alignment: .top) {
                if waiting {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(model.isImporting ? "Home after import" : "Saving voice-over…")
                            .font(.footnote)
                        Button("Stay") { waiting = false }
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .padding(.horizontal, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.leading, 4)
                }
            }
    }

    private func leaveWhenReady() {
        waiting = false
        guard model.message == nil, !model.isDragging else { return }
        if model.readyToLeave {
            showProjects()
        } else if model.isImporting || model.pendingVoiceOvers > 0 {
            waiting = true
        } else if model.exporter.isExporting {
            model.message = "Finish the export before going Home."
        }
    }
}

struct ProjectSaveConflict: ViewModifier {
    @ObservedObject var model: EditorModel
    var busy = false
    let saveCopy: @MainActor () async throws -> Void
    @State private var copying = false
    @State private var failed = false
    @State private var sourceChanged = false

    func body(content: Content) -> some View {
        let removed = model.saveConflict == .removed
        content
            .disabled(copying)
            .overlay {
                if copying {
                    ProgressView("Saving project copy…")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .alert(removed ? "Project no longer available" : "Project changed in another window",
                   isPresented: Binding(get: {
                       model.saveConflict != nil && model.readyToLeave && !busy && !copying && !failed && model.message == nil
                   }, set: { if !$0 { model.saveConflict = nil } })) {
                Button(removed ? "Save timeline copy" : "Save a copy and go Home") {
                    copying = true
                    Task { @MainActor in
                        defer { copying = false }
                        do { try await saveCopy() }
                        catch ProjectStore.Failure.changed { sourceChanged = true; failed = true }
                        catch { sourceChanged = false; failed = true }
                    }
                }
                Button("Keep editing", role: .cancel) {}
            } message: {
                if model.conflictBackupFailed {
                    Text("The latest edits couldn’t be backed up. Keep this window open, check storage and save a copy before closing the app.")
                } else {
                    Text(removed
                         ? "Keep your edits as a new project. You’ll need to relink missing media."
                         : "Save this window’s edits as a new project. The other version stays intact. Relink any missing media in the copy.")
                }
            }
            .alert("Couldn’t save the copy", isPresented: $failed) {
                Button("OK") {}
            } message: {
                Text(sourceChanged
                     ? "The project or its files changed. Your edits are still open. Finish edits in other windows and check the original media in Files, then try saving a copy again."
                     : "Your edits are still open. Check available storage and try saving a copy again.")
            }
    }
}
