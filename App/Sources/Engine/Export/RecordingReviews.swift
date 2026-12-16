import EditorCore
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Private to this installation. Never include these local file identities in
/// a Project, version, exchange file or archive. Only the selected recording
/// and treatment are approved, never a directory or an entire timeline.
struct RecordingReviews: Sendable {
    enum Treatment: String, Sendable { case audio, picture }

    struct Source: Hashable, Sendable {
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

    struct Snapshot: Equatable, Sendable {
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

    // NSCache is thread-safe. A main-actor preflight can reuse the result
    // from a worker only while the private file has the exact same identity.
    private final class Memory: @unchecked Sendable {
        final class Entry {
            let project: UUID
            let snapshot: Snapshot

            init(_ project: UUID, _ snapshot: Snapshot) {
                self.project = project
                self.snapshot = snapshot
            }
        }

        let files = NSCache<NSURL, Entry>()
        init() {
            files.countLimit = 4
            files.totalCostLimit = 16 << 20
        }
    }

    private static let memory = Memory()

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
        if let last = Self.memory.files.object(forKey: file as NSURL), last.project == project,
           last.snapshot.revision == identity { return last.snapshot }
        var snapshot = Snapshot(revision: identity, damaged: true)
        guard identity.byteCount <= 16 << 20, let bytes = try? Data(contentsOf: file) else { return snapshot }
        if let saved = try? JSONDecoder().decode(Envelope.self, from: bytes),
           VersionIndex.fingerprint(saved.content) == saved.checksum,
           let payload = try? JSONDecoder().decode(Payload.self, from: saved.content),
           payload.format == 1, payload.project == project {
            snapshot = Snapshot(entries: payload.entries, revision: identity)
        }
        guard MediaFileIdentity.readOnWorker(file) == identity else { return Snapshot(revision: identity, damaged: true) }
        Self.memory.files.setObject(Memory.Entry(project, snapshot), forKey: file as NSURL, cost: bytes.count)
        return snapshot
    }

    /// Defer unusually large cold reads until a worker can decode them.
    /// Subsequent preflights will still recheck the exact disk revision.
    var needsPreparation: Bool {
        guard let current = MediaFileIdentity.readOnWorker(file), current.byteCount > 128 << 10,
              current.byteCount <= 16 << 20 else { return false }
        let last = Self.memory.files.object(forKey: file as NSURL)
        return last?.project != project || last?.snapshot.revision != current
    }

    func prepareIfNeeded() async {
        guard needsPreparation else { return }
        await Task.detached(priority: .userInitiated) { _ = read() }.value
    }

    private func encoded(_ entries: [String: String]) throws -> Data {
        let content = try JSONEncoder().encode(Payload(format: 1, project: project, entries: entries))
        let bytes = try JSONEncoder().encode(Envelope(content: content, checksum: VersionIndex.fingerprint(content)))
        guard bytes.count <= 16 << 20 else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        return bytes
    }

    /// Prepare the large file off-main. Publication below runs only after
    /// the editor has also checked the open asset and the timeline again.
    final class Staged: Sendable {
        private let directory: URL
        private let content: URL
        private let destination: URL
        private let prior: MediaFileIdentity?
        private let source: Source
        private let revision: MediaFileIdentity
        private let folder: URL

        fileprivate init(bytes: Data, destination: URL, prior: MediaFileIdentity?,
                         source: Source, revision: MediaFileIdentity, folder: URL) throws {
            let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                        appropriateFor: destination, create: true)
            self.directory = directory
            self.content = directory.appendingPathComponent("review.json")
            self.destination = destination
            self.prior = prior
            self.source = source
            self.revision = revision
            self.folder = folder
            do { try bytes.write(to: content, options: .withoutOverwriting) }
            catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }

        deinit {
            let folder = directory
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
        }

        /// No suspension between the final identity checks and same-volume
        /// rename. A different window may have confirmed another row.
        func publish() throws {
            try Task.checkCancellation()
            guard MediaFileIdentity.readOnWorker(destination) == prior,
                  prior != nil || !FileManager.default.fileExists(atPath: destination.path),
                  source.current(in: folder) == revision else {
                throw ExportError.failed("The recording or its review changed. Check it again.")
            }
            guard rename(content.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    /// Explicit decision on exactly one row. Re-read the ledger and original
    /// after the user has had time to check playback or switch windows.
    func prepare(_ source: Source, revision: MediaFileIdentity, in folder: URL, expected: Snapshot) throws -> Staged {
        try Task.checkCancellation()
        let current = read()
        guard current == expected, source.current(in: folder) == revision else {
            throw ExportError.failed("The recording or its review changed. Reopen the project and check it again.")
        }
        var entries = current.entries
        entries[source.key] = revision.renderToken
        let bytes = try encoded(entries)
        try Task.checkCancellation()
        return try Staged(bytes: bytes, destination: file, prior: current.revision,
                          source: source, revision: revision, folder: folder)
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
        if entries != current.entries { try encoded(entries).write(to: file, options: .atomic) }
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
            // A transition can draw a clip through its handles outside the
            // ordinary clip range. Keep that conservative check.
            guard clip.range.overlaps(range) else {
                result.insert(Source(item, .picture))
                return
            }
            let first = clip.sourceTime(at: max(range.start, clip.start))
            // The out point belongs to the next export. A hold that turns on
            // there must not request approval for an entirely uncovered intro.
            let last = clip.sourceTime(at: min(range.end, clip.end) - Time(flicks: 1))
            if clip.masks.contains(where: { activeMask($0, from: min(first, last), through: max(first, last)) }) {
                result.insert(Source(item, .picture))
            }
        }
        return result
    }

    private static func activeMask(_ mask: Mask, from first: Time, through last: Time) -> Bool {
        guard mask.hasTrackedRedaction else { return false }
        if mask.needsRedaction(at: first) || mask.needsRedaction(at: last) { return true }
        guard first < last else { return false }
        let keys = mask.opacity.keyframes
        if keys.contains(where: { first < $0.time && $0.time < last && $0.value > 0 }) { return true }
        // Graph handles can raise opacity between two zero-valued keys.
        for (a, b) in zip(keys, keys.dropFirst()) where a.time < last && b.time > first {
            guard let left = a.temporal, let right = b.temporal, left.outgoing != .hold else { continue }
            if left.outgoing == .bezier && left.outHandle.speed > 0
                || right.incoming == .bezier && right.inHandle.speed < 0 { return true }
        }
        return false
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
