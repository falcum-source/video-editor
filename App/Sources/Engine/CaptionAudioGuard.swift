import AVFoundation
import EditorCore
import Foundation

/// The project and microphone IDs can remain identical while Files replaces
/// a recording. Pin just the routes actually used, across both Automatic
/// passes, and check the same original and reversed files before publishing.
@MainActor
final class CaptionAudioGuard {
    struct Changed: LocalizedError {
        var name: String?
        var preparingReverse = false

        var errorDescription: String? {
            let source = name.map { "“\($0)”" } ?? "the recording"
            if preparingReverse {
                return "Reversed sound for \(source) isn’t ready. Wait for reversal to finish, then generate captions again."
            }
            return "Can’t verify \(source) or its audio tracks. Reopen the project, check the tracks and generate captions again."
        }
    }

    private let library: MediaLibrary
    private var reviewed: [UUID: MediaFileIdentity] = [:]
    private var opened: [UUID: UUID] = [:]
    private var reversed: [UUID: UUID] = [:]
    private var passes: [ExportAudioSources] = []

    /// Snapshot open sources before the permission prompt. Legacy media can
    /// still be opened and have its track IDs discovered after permission.
    init(_ project: Project, library: MediaLibrary) {
        self.library = library
        for item in project.media where item.kind == .video || item.kind == .audio {
            reviewed[item.id] = library.entry(item.id)?.fileIdentity
        }
    }

    func capture(_ listening: Project) throws -> ExportAudioSources {
        var sources = ExportAudioSources(range: TimeRange(start: .zero, duration: listening.duration))
        var preparingReverse = false
        let changed = CaptionInputs.unverifiedRecording(in: listening, include: { item, clip in
            let id = item.id
            guard let entry = library.entry(id), opened[id] == entry.loadID else { return false }
            let copy = clip.reversed ? library.reversed.entry(id) : nil
            if clip.reversed {
                guard let copy, reversed[id] == nil || reversed[id] == copy.loadID,
                      clip.audioStreams(of: entry.streams.count).allSatisfy({ copy.audio(stream: $0) != nil }) else {
                    preparingReverse = true
                    return false
                }
                reversed[id] = copy.loadID
            }
            do { try sources.include(clip, item: item, source: entry, reverse: copy) }
            catch { return false }
            return true
        }, matches: { item in
            let id = item.id
            guard let entry = library.entry(id), let revision = entry.fileIdentity,
                  reviewed[id] == nil || reviewed[id] == revision,
                  opened[id] == nil || opened[id] == entry.loadID,
                  entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL,
                  entry.matchesCensorTracks(of: item) else { return false }
            opened[id] = entry.loadID
            return true
        })
        if let changed { throw Changed(name: changed.name, preparingReverse: preparingReverse) }
        passes.append(sources)
        return sources
    }

    func isCurrent() async -> Bool {
        do {
            for pass in passes { try await pass.verify() }
        } catch { return false }
        return !Task.isCancelled && opened.allSatisfy { library.entry($0.key)?.loadID == $0.value }
            && reversed.allSatisfy { library.reversed.entry($0.key)?.loadID == $0.value }
    }
}
