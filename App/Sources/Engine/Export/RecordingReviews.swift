import EditorCore
import Foundation

/// Private to this installation. Never include these local file identities in
/// a Project, version, exchange file or archive. Only the selected recording
/// and treatment are approved, never a directory or an entire timeline.
struct RecordingReviews {
    enum Treatment: String, Codable { case audio, picture }

    struct Source: Hashable {
        let media: UUID
        let name: String
        let treatment: Treatment

        init(_ item: MediaItem, _ treatment: Treatment) {
            media = item.id
            name = item.fileName
            self.treatment = treatment
        }

        var key: String { media.uuidString + "/" + treatment.rawValue + "/" + Data(name.utf8).base64EncodedString() }

        func current(in folder: URL) -> MediaFileIdentity? {
            guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/"),
                  !name.unicodeScalars.contains("\0") else { return nil }
            return MediaFileIdentity.readOnWorker(folder.appendingPathComponent(name))
        }
    }

    struct Snapshot: Equatable {
        fileprivate var entries: [String: String] = [:]
        fileprivate var revision: MediaFileIdentity?
        fileprivate var damaged = false

        func permits(_ source: Source, _ token: String?) -> Bool {
            guard !damaged, let token, !token.isEmpty else { return false }
            return entries[source.key] == token
        }

        func reason(for source: Source) -> String {
            if damaged { return "The saved review record is damaged. Confirm each affected recording again." }
            if entries[source.key] == nil { return "No local review for this file." }
            return "The recording may have changed."
        }
    }

    private struct Payload: Codable {
        let format: Int
        let project: UUID
        let entries: [String: String]
    }

    private struct Envelope: Codable {
        let content: Data
        let checksum: String
    }

    let file: URL
    let project: UUID

    init(root: URL, project: UUID) {
        self.project = project
        file = root.appendingPathComponent(project.uuidString + ".json")
    }

    /// Main thread serializes review writes across windows. An unreadable
    /// ledger must never act as permission to use new files.
    func read() -> Snapshot {
        guard let identity = MediaFileIdentity.readOnWorker(file) else {
            return Snapshot(damaged: FileManager.default.fileExists(atPath: file.path))
        }
        guard identity.byteCount <= 16 << 20, let bytes = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(Envelope.self, from: bytes),
              VersionIndex.fingerprint(saved.content) == saved.checksum,
              let payload = try? JSONDecoder().decode(Payload.self, from: saved.content),
              payload.format == 1, payload.project == project, MediaFileIdentity.readOnWorker(file) == identity else {
            return Snapshot(revision: identity, damaged: true)
        }
        return Snapshot(entries: payload.entries, revision: identity)
    }

    private func write(_ entries: [String: String]) throws {
        let content = try JSONEncoder().encode(Payload(format: 1, project: project, entries: entries))
        let bytes = try JSONEncoder().encode(Envelope(content: content, checksum: VersionIndex.fingerprint(content)))
        guard bytes.count <= 16 << 20 else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file, options: .atomic)
    }

    /// Explicit decision on exactly one row. Re-read the ledger and original
    /// after the user has had time to check playback or switch windows.
    func confirm(_ source: Source, revision: MediaFileIdentity, in folder: URL, expected: Snapshot) throws {
        let current = read()
        guard current == expected, source.current(in: folder) == revision else {
            throw ExportError.failed("The recording or its review changed. Reopen the project and check it again.")
        }
        var entries = current.entries
        entries[source.key] = revision.renderToken
        try write(entries)
    }

    /// A new scan or an explicitly reviewed relink may initialize a new
    /// binding. Neither an autosave nor an additional edit can reset one.
    func rememberNew(_ reviewed: [Source: MediaFileIdentity], in folder: URL) throws {
        guard !reviewed.isEmpty else { return }
        let current = read()
        guard !current.damaged else { return }
        var entries = current.entries
        for (source, revision) in reviewed where entries[source.key] == nil && source.current(in: folder) == revision {
            entries[source.key] = revision.renderToken
        }
        if entries != current.entries { try write(entries) }
    }

    /// Caller guards the original before and after copying. A copied inode
    /// only inherits a review if the actual source still matched that review.
    func transfer(_ items: [MediaItem], from folder: URL, to target: RecordingReviews, in destination: URL) throws {
        let original = read()
        guard !original.entries.isEmpty else { return }
        var confirmed = [Source: MediaFileIdentity]()
        for item in items {
            for treatment in [Treatment.audio, .picture] {
                let source = Source(item, treatment)
                guard original.entries[source.key] != nil,
                      original.permits(source, source.current(in: folder)?.renderToken) else { continue }
                confirmed[source] = source.current(in: destination)
            }
        }
        try target.rememberNew(confirmed, in: destination)
    }

    static func protectedSources(_ project: Project) -> Set<Source> {
        var result = Set<Source>()
        let media = Dictionary(project.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func collect(_ tracks: [Track]) {
            for track in tracks {
                for clip in track.clips {
                    guard let item = media[clip.mediaID] else { continue }
                    if clip.censors?.isEmpty == false { result.insert(Source(item, .audio)) }
                    if item.kind == .video, clip.masks.contains(where: \.hasTrackedRedaction) {
                        result.insert(Source(item, .picture))
                    }
                }
            }
        }
        collect(project.tracks)
        for nested in project.nested { collect(nested.tracks) }
        return result
    }

    static func required(_ project: Project, range: TimeRange, video: Bool, audio: Bool) -> Set<Source> {
        let protected = protectedSources(project)
        guard !protected.isEmpty else { return [] }
        // A replacement can move dialogue to a still-audible sibling
        // microphone even if the strip containing the bleep is muted.
        var censored = Set<UUID>()
        if audio, protected.contains(where: { $0.treatment == .audio }) {
            for track in project.flattenedForPlayback().tracks {
                for clip in track.clips where clip.isEnabled {
                    if clip.censors?.contains(where: { $0.interval(in: clip)?.overlaps(range) == true }) == true {
                        censored.insert(clip.mediaID)
                    }
                }
            }
        }
        var result = Set<Source>()
        ExportSources.visit(project, range: range, video: video, audio: audio) { item, clip, picture, sound in
            if sound, censored.contains(item.id) || (!clip.range.overlaps(range) && clip.censors?.isEmpty == false) {
                result.insert(Source(item, .audio))
            }
            guard picture, item.kind == .video, clip.masks.contains(where: \.hasTrackedRedaction) else { return }
            let first = clip.sourceTime(at: max(range.start, clip.start))
            let last = clip.sourceTime(at: min(range.end, clip.end))
            let span = TimeRange(start: min(first, last), end: max(first, last))
            if !clip.range.overlaps(range) || clip.masks.contains(where: { mask in
                mask.hasTrackedRedaction && (mask.needsRedaction(at: first) || mask.needsRedaction(at: last)
                    || mask.opacity.keyframes.contains { span.contains($0.time) && $0.value > 0 })
            }) { result.insert(Source(item, .picture)) }
        }
        return result
    }

    func require(_ sources: Set<Source>, token: (Source) -> String?) throws {
        guard !sources.isEmpty else { return }
        let saved = read()
        for source in sources where !saved.permits(source, token(source)) {
            let check = source.treatment == .audio ? "censored audio" : "tracked masks"
            throw ExportError.failed("Check the \(check) for “\(source.name)” in this project. Open Export and confirm the recording before sharing.")
        }
    }
}
