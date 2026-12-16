import AVFoundation
import EditorCore
import Foundation

enum RelinkError: Error { case missingTrack(Int) }

// Projects brought in from other editors (Core/Sources/EditorCore/Import): their media starts unlinked.
extension EditorModel {
    /// Attaches a file to an imported project's media item: copies it in, then points every clip that uses the item
    /// at it, as one undo step. Returns notes for the user (clips shortened or removed because the file is shorter
    /// or of another kind); nil, with `message` set, if the file couldn't be used. A security-scoped URL (Files app)
    /// is handled here. Without a reviewer, skip changes to clip lengths or existing redactions.
    @MainActor
    func relink(mediaID: UUID, to url: URL, automatic: MediaFileIdentity? = nil,
                confirmChanges: (@MainActor ([String]) async -> Bool)? = nil) async -> [String]? {
        guard let wanted = rootProject.mediaItem(mediaID), wanted.hasFile, !isGone, ownsSavedSource() else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let staged: MediaLibrary.Staged
        var kept = false
        var receipt: MediaImportReceipt?
        defer {
            if let receipt {
                if kept { pendingImports.append(receipt) }
                else { _ = receipt.retire(saved: rootProject, media: library.folder) }
            }
        }
        do {
            // A second window can duplicate the saved project while Locate
            // waits for approval. Exclude this recording until autosave commits it.
            var batch = try MediaImportBatch(root: store.root)
            defer { batch.cleanUp() }
            try await batch.add(url, index: 0, expected: automatic)
            guard let input = batch.inputs.first, !isGone, ownsSavedSource(), !Task.isCancelled,
                  rootProject.mediaItem(mediaID) == wanted else { return nil }
            receipt = try MediaImportReceipt(batch, in: store.importReceipts(rootProject.id))
            staged = try await library.stageImport(at: input.url, name: wanted.name, moving: true,
                                                   expected: input.revision, id: input.id)
        } catch {
            message = "Couldn't use \(url.lastPathComponent): \(error.localizedDescription)"
            return nil
        }
        let copied = staged.item
        defer { if !kept { library.discard(staged) } }
        guard wanted.fileName.isEmpty || copied.kind == wanted.kind else {
            message = "Choose the same type of media as \(wanted.name)."
            return nil
        }
        // EDL times are the source's own timecode: the file's start timecode says where its first frame is.
        var start: Time?
        if wanted.fileName.isEmpty, EditorModel.usesTimecode(mediaID, in: rootProject) {
            start = await EditorModel.startTimecode(of: library.url(copied)) ?? .zero
        }
        let before = rootProject
        guard before.mediaItem(mediaID) == wanted else { return nil }
        let proposal: Project
        var notes: [String]
        do {
            (proposal, notes) = try await Self.relinkProposal(before, mediaID: mediaID, file: copied, start: start)
        } catch RelinkError.missingTrack(let index) {
            message = "Choose a file with audio track \(min(index, Int.max - 1) + 1). The timeline still uses it."
            return nil
        } catch {
            message = "\(url.lastPathComponent) can't be used for \(wanted.name)."
            return nil
        }
        let transcript = transcripts.transcript(mediaID)
        if transcript != nil {
            notes.append("The previous transcript will be saved in the project’s Previous Transcripts folder. Transcribe the new file to use its words.")
        }
        if !notes.isEmpty {
            guard let confirmChanges else {
                message = "Locate \(wanted.name) manually to review changes to its clips."
                return nil
            }
            guard await confirmChanges(notes), !Task.isCancelled else { return nil }
        }
        // Use the exact tracks behind the warning, not a new probe after the user decides.
        let prepared = staged.playback
        let reviewMotion = Self.checkMotionAfterRelink(mediaID, in: proposal)
        let chosenRevision = reviewMotion ? await MediaFileIdentity.read(url) : nil
        guard !isDragging, !isGone, !Task.isCancelled, rootProject == before,
              ownsSavedSource(), transcripts.transcript(mediaID) == transcript else {
            message = "The project changed. Choose the file again."
            return nil
        }
        guard MediaFileIdentity.readOnWorker(library.url(copied)) == staged.revision else {
            message = "The file changed during review. Use Locate to choose it again."
            return nil
        }
        // A recording absent during the folder scan may since have come
        // back online. Never redirect its clips on a name match alone.
        if automatic != nil, !wanted.fileName.isEmpty {
            do {
                _ = try FileManager.default.attributesOfItem(atPath: library.url(wanted).path)
                message = "The original for \(wanted.name) is back. Use Locate to replace it."
                return nil
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // Confirmed missing.
            } catch {
                message = "Couldn’t check the original for \(wanted.name). Try Locate when it’s available."
                return nil
            }
        }
        if !notes.isEmpty { snapshotBefore("Relink media") }
        do {
            try invalidateRelinkAnalysis(mediaID, from: wanted.fileName, to: copied.fileName)
        } catch {
            message = "Couldn’t update the saved analysis for \(wanted.name). Reopen the project and try again."
            return nil
        }
        // No suspension between publishing the tracks and the history change that rebuilds playback.
        let previous = library.entry(mediaID)
        library.install(prepared, for: mediaID)
        kept = editProject("Relink \(wanted.name)") { $0 = proposal }
        if !kept {
            library.install(previous, for: mediaID)
            return nil
        }
        if !notes.isEmpty {
            rememberRecordingChecks(previous: before, audio: [mediaID], pictures: [mediaID])
        }
        if reviewMotion, chosenRevision == nil || chosenRevision != previous?.fileIdentity {
            notes.append("Check stabilisation and masks on \(wanted.name). They still use the previous recording’s settings.")
        }
        return notes
    }

    /// Tracked redactions were reviewed before linking. Other masks and
    /// stabilisation can also need adjustments on a different shot.
    static func checkMotionAfterRelink(_ mediaID: UUID, in project: Project) -> Bool {
        func usesMotion(_ track: Track) -> Bool {
            track.kind == .video && track.clips.contains { clip in
                clip.mediaID == mediaID && (clip.stabilization != nil || clip.masks.contains { !$0.hasTrackedRedaction })
            }
        }
        return project.tracks.contains(where: usesMotion)
            || project.nested.contains { $0.tracks.contains(where: usesMotion) }
    }

    /// Waveforms and proxies include the copied filename in their keys. The following caches
    /// retain a media ID across replacements and need explicit invalidation.
    @MainActor
    private func invalidateRelinkAnalysis(_ id: UUID, from source: String, to target: String) throws {
        try removeRecordingAnalysis(id, in: analysisFolder)
        analysisAudio.forget(id)
        thumbnails.removeAll()
        try transcripts.archiveForRelink(id, from: source, restoring: target)
    }

    /// A restored version can point the same media ID at a different recording.
    /// A copy has its own analysis folder and must leave the open editor alone.
    @MainActor
    func invalidateChangedAnalysis(from source: Project, to restored: Project, in projectFolder: URL) throws {
        let old = Dictionary(source.media.map { ($0.id, $0.fileName) }, uniquingKeysWith: { first, _ in first })
        let folder = projectFolder.appendingPathComponent(StabilizationLibrary.folderName, isDirectory: true)
        for item in restored.media {
            guard let previous = old[item.id], previous != item.fileName else { continue }
            try removeRecordingAnalysis(item.id, in: folder)
            if restored.id == rootProject.id { analysisAudio.forget(item.id) }
        }
    }

    @MainActor
    func removeRecordingAnalysis(_ id: UUID, in folder: URL) throws {
        for name in [HighlightLibrary.fileName(id), SceneLibrary.fileName(id)] {
            do {
                let file = folder.appendingPathComponent(name)
                guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw CocoaError(.fileReadUnknown)
                }
                try FileManager.default.removeItem(at: file)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { }
        }
        HighlightLibrary.shared.forget(id, in: folder)
        SceneLibrary.shared.forget(id, in: folder)
    }

    /// The Core edit updates one timeline at a time. Review every use before committing any of them.
    static func relinkProposal(_ before: Project, mediaID: UUID, file: MediaItem,
                               start: Time?) async throws -> (Project, [String]) {
        var proposal = before
        var notes = try proposal.relink(mediaID, to: file, timecodeStart: start)
        for sequence in before.nested where sequence.tracks.contains(where: { track in
            track.clips.contains { $0.mediaID == mediaID }
        }) {
            guard var view = proposal.focused(on: sequence.id) else { throw NestError.noSuchSequence }
            let changes = try view.relink(mediaID, to: file, timecodeStart: start)
            notes += changes.map { sequence.name + " — " + $0 }
            proposal.absorb(view)
        }
        // An imported source may have no stream metadata. A merged strip may also
        // carry a censor for a specific track even though it plays all tracks.
        let count = file.audioStreamCount
        var censored = false, tracked = false
        for tracks in [proposal.tracks] + proposal.nested.map(\.tracks) {
            for track in tracks {
                for clip in track.clips where clip.mediaID == mediaID {
                    if clip.censors?.isEmpty == false { censored = true }
                    if clip.masks.contains(where: \.hasTrackedRedaction) { tracked = true }
                    if let index = clip.audioStream, index > 0, index >= count {
                        throw RelinkError.missingTrack(index)
                    }
                    if let edit = clip.censors?.first(where: { $0.stream >= count }) {
                        throw RelinkError.missingTrack(edit.stream)
                    }
                }
            }
        }
        guard proposal.problems().isEmpty else { throw EditError.outOfRange }
        // The new file becomes the saved track mapping on acceptance. Compare
        // against the old mapping now, even for a same-count microphone swap.
        var warnings: [String] = []
        if censored, let original = before.mediaItem(mediaID) {
            let ids = file.audioStreams?.map(\.trackID) ?? []
            let changed = original.audioStreamCount != count || !original.matchesAudioTrackIDs(ids)
            let reason = changed ? "Audio tracks differ. " : ""
            warnings.append(reason + "Auto censor keeps the old track numbers and times. Check each mic for exposed speech before sharing.")
        }
        if tracked {
            warnings.append("Tracked masks keep their old positions and may miss faces. Check them before sharing.")
        }
        return (proposal, warnings + notes)
    }

    /// Check the project's copies only when the user requests relinking. Keep the saved filenames
    /// until an actual replacement succeeds so returning the folder to its old location still works.
    @MainActor
    func missingMediaFiles() async -> [MediaItem] {
        let media = rootProject.media
        let folder = library.folder
        return await Task.detached(priority: .userInitiated) {
            media.filter { item in
                guard item.hasFile else { return false }
                if item.fileName.isEmpty { return true }
                let url = folder.appendingPathComponent(item.fileName)
                return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != true
            }
        }.value
    }

    /// The imported project's media that has no file yet.
    var unlinkedMedia: [MediaItem] { project.unlinkedMedia }

    /// Whether the importer said this item's source times are timecode (an EDL's). Remembered nowhere else: an
    /// EDL's clips start at a source time of an hour or more, far past any file's length.
    private static func usesTimecode(_ mediaID: UUID, in project: Project) -> Bool {
        let starts = project.tracks.flatMap(\.clips).filter { $0.mediaID == mediaID }.map(\.sourceStart)
        return starts.contains { $0 >= Time(seconds: 600) }
    }

    /// The first timecode of a file's timecode track, as a time, or nil when it has none.
    private static func startTimecode(of url: URL) async -> Time? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .timecode).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading(), let sample = output.copyNextSampleBuffer(),
              let block = CMSampleBufferGetDataBuffer(sample),
              let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        reader.cancelReading()
        var frame: UInt32 = 0
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 4, destination: &frame) == kCMBlockBufferNoErr
        else { return nil }
        let frameDuration = CMTimeCodeFormatDescriptionGetFrameDuration(format)
        guard frameDuration.isNumeric, frameDuration.value > 0 else { return nil }
        let frames = Int64(UInt32(bigEndian: frame))
        return Time(CMTimeMultiply(frameDuration, multiplier: Int32(clamping: frames)))
    }
}
